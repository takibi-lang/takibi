#!/usr/bin/env python3
"""The first riscv32 image that links the memory and process core, on QEMU
virt with 8 MiB and one hart (GitHub issue #1841 slice 26, #1844 slice 27),
and the first program it runs (#1563 slice 29), which draws through /dev/fb0
(slice 30).

run_riscv32_core_qemutest.py [--compile-only | [--soc] [--controls]] <takibi> <build-dir>
    Compile buildcheck_riscv32_compile.py's CORE_SET with
    kernel/tests/riscv32_core/core_boot.tkb, link it at the RAM's start and
    boot it. The kernel fills the machine with processes until none can be
    had, once for lack of pages and once for lack of stack slots, resets the
    process table each time and compares the page, slot and record counts.
    Then it starts kernel/tests/riscv32_core/program/first.tkb as PID 1, a
    static ELF32 file linked at PROGRAM_BASE (ET_EXEC, #2495), built here and
    embedded in the kernel, and idles. The program says
    its name, and two bytes are sent to the UART, each a second after the
    program's last line; each must come through the PLIC, wake the hart, which
    must have slept in between, and reach the program, which says which key it
    read and leaves with status 42. Before that the kernel reads a DTB of the
    takibi-hardware SoC's shape (soc_dtb), which QEMU's loader device puts at
    the SoC's address in the flash window: the UART there is PLIC source 1,
    not 10. The program also draws a picture through a mapping of /dev/fb0, on
    a framebuffer that the kernel image makes of memory (fb_standin.tkb). After
    the program's end this script stops the guest and has QEMU itself write out
    the registers and the pixels, and compares every pixel, the palette and the
    output enable with fb_picture's own formulas: nothing the kernel or the
    program says about the picture counts. A second boot has program/moving.S,
    a static position-independent file (ET_DYN), in the place of the first
    program's bytes: the kernel loads both kinds. A third boot is another root,
    slides_boot.tkb, whose program is the slide viewer, program/viewer.tkb
    (#1628), and which carries an ext2 image with the slide file: keys change its slides, and QEMU writes out the device's memory at
    each of its prompts, which must be that slide of the slide file, to the
    pixel. A fourth has program/family.tkb in the viewer's place (#1563): it
    forks, waits and takes signals, traps with sp 0 and another hart's number in
    tp (#2063), and says a line for each part that passed.
    A fifth has program/files.tkb there: it reads the files of an ext2 image
    that root_image makes and the kernel embeds, asks for their status, and is
    refused whatever would change one, with the errors of a Linux whose root is
    mounted read only. A sixth has program/exec.tkb: a child that it forks runs
    program/second.tkb of that image by path, which checks what it was left, and
    each file that execve must refuse is refused to PID 1, which goes on. A seventh
    has program/calls.tkb (#2578): the system calls that rv32 answers since then,
    each with the answers and the record layout of Linux's rv32. It ends by
    reboot(2), which must stop the machine (#2585). An eighth
    is of production_boot.tkb, the boot of arm64's production image
    (kernel/init/production.tkb): it starts PID 1 from the ext2 image.
    Requires the boot line
    that names S-mode (#2434), "core: boot thread ready", the three PASS lines,
    the program's lines and no FAIL line.

--compile-only compiles the programs and each root and boots nothing: langcheck
runs it, so that a gate that skips riscvcheck compiles them too (#1973).

--soc runs another root of the same core, soc_i9_slides.tkb, in the
takibi-hardware SoC's simulation with its framebuffer (#1628): it starts the
viewer, whose lines for three slides, changed by typed keys, are compared with
the slide file. Before that it runs soc_i9_program.tkb there, which starts
first.tkb:
SCREEN_SOURCE simulates the SoC, decodes what its HDMI pins send, and the frame
that begins after the program's end must be fb_picture's to the pixel. Nobody
cleans a cache in between, so a store of the program that stayed in one would
be missing there. The controls are a wrong sum, a UART receive interrupt left
off, and FB_PLANTS' fb-lost, which only the decoded frame can see.

--controls also plants, in core_boot.tkb, a round that does not reset the
table, a slot count left low, an event at every idle pass so that the hart
never sleeps, a UART receive interrupt left off, and a received byte that the
terminal is not given. The first three must print their FAIL line, and none
may print the line it breaks. The same for the unplanted kernel with a DTB
that names source 10, and with none; with three faults in the kernel's own
sources (FB_PLANTS): a wrong line length reported, no bound on a mapping, and a
mapping whose every page is the buffer's last one, which only the comparison of
the pixels can see; with the faults in fork, waitid, signals, the tick and pselect6
(FAMILY_PLANTS), each of which must stop program/family.tkb at the step that
looks for it; with a root that files open for writing on and a disk that is a
block off (FILES_PLANTS); with three faults in execve (EXEC_PLANTS); with records in the
64-bit layout or cut to 32 bits, a call whose flags are lost, a thread without a
thread pointer of its own and a power-off that does not stop the machine
(CALLS_PLANTS); with a slide file in the viewer that has one pixel changed
which the viewer's sum does not cover, with two slides exchanged, with a wrong
magic number and with slides of another shape; and with the first program linked at LOW_BASE, where a
linker puts it when nobody says otherwise, below the user window, and with a
segment whose size wraps 2^32, both of which must be refused before they run.

Both runs also boot the kernel with a DTB that asks it to overflow its boot
stack, and one that asks for a process's (#2501): each must end in the report
that names the stack and the hart. --controls plants a static stack without its
guard page, a trap entry that does not look at sp, and a kernel that keeps the
tp of a program without a stack.

No boot may make a misaligned access, in any mode: QEMU ends at the first one
(qemu_alignment.py, #2531). --controls plants kernels that read and write a
user word with one access.

Every boot starts in RAM that is not 0 (harness.used_ram, #2514); --controls
plants an entry that leaves the static stacks' preempt words as they are."""
import concurrent.futures
import json
import os
import re
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time

import buildcheck_riscv32_compile as compile_check
import qemu_alignment
import run_riscv32_kernel_qemutest as harness
import slides
from layout_text import AnchorCountError, layout_replace_once
from make_fdt_fixture import Builder
from pass_line import report_pass
from qemu_vcpu_lease import build_then_lease

ROOT = harness.ROOT
LANE = "riscv32-core-qemu"
CORE = "kernel/tests/riscv32_core/"
MAIN = CORE + "core_boot.tkb"
SLIDES_QEMU_MAIN = CORE + "slides_boot.tkb"
# The roots that mount root_image's ext2 image: they link the block device in
# memory where the others have none.
SLIDES_MAIN = CORE + "soc_i9_slides.tkb"
# The neutral production boot, which defines what standin.tkb does for the others.
PRODUCTION_MAIN = CORE + "production_boot.tkb"
ROOTS_WITH_FILES = (SLIDES_QEMU_MAIN, SLIDES_MAIN, PRODUCTION_MAIN)
BLOCK_ABSENT = "kernel/platform/soc_i9/block_absent.tkb"
BLOCK_MEMORY = "kernel/platform/soc_i9/block_memory.tkb"
ENTRIES = ["main", "secondary_main", "kernel_invariant_evidence",
           "riscv_trap_exception", "riscv_trap_interrupt",
           "__udivdi3", "__umoddi3"] + [
    "kernel_idle_%s_reenter" % why
    for why in ("exit", "block", "yield", "tick", "boot")]
# What the assembly enters, and where a wfi may stand: the kernel harness's
# names, and neutral code's park.
ASM_ENTRIES = harness.ASM_ENTRIES + harness.USER_ENTRY_ENTRIES
WFI_SYMBOLS = (harness.WFI_SYMBOLS + " cpu_wait_for_interrupt")
MODE = b"takibi kernel: S-mode\n"
READY = b"core: boot thread ready"
PASS = b"PASS riscv32 core: stacks run out and come back"
PASS_KEY = b"PASS riscv32 core: a key wakes the sleeping hart"
PASS_LOG = b"PASS riscv32 core: a log line does not wait for the UART"
LOG_WAITED = b"a log line waited for the UART\n"
# Queued before a stack overflow, and sent by the crash report (#2581).
HELD = b"core: echo"
HELD_LATE = "the queued output came after the report"
PASS_DTB = b"PASS riscv32 core: the SoC's DTB is read from the flash window"
MISREAD = b"the SoC's DTB is misread: source "
SOC_DTB_ADDRESS = 0x20200000  # Soc_map's flash_base + flash_dtb_offset
# What the program prints before it waits for a key, and the keys.
PROGRAM_UP = b"first: up\n"
PROGRAM_KEYS = (b"first: key a\n", b"first: key z\n")
WAITS = (PROGRAM_UP, PROGRAM_KEYS[0])
KEYS = (b"a", b"z")
KEY_AFTER = 1.0
KEY_ANSWER = 10.0
QMP_TIMEOUT = 30.0
FAIL = b"FAIL riscv32 core: "
# The geometry of the stand-in framebuffer, as the program must see it: width,
# height, bits a pixel, bytes a line, bytes in all.
FB_WIDTH, FB_HEIGHT, FB_LINE = 640, 480, 320
FB_BYTES = FB_LINE * FB_HEIGHT
FB_WINDOW = 0x26000  # whole pages; the bytes past FB_BYTES stay as they were
FB_CTRL, FB_PALETTE, FB_REGISTERS = 0x04, 0x40, 0x80
FB_LINE_SEEN = b"first: fb 640 480 4 320 153600\n"
# The program's exit, which is PID 1's and so ends the run: 40 and one for each
# key it read.
END = b"init: PID 1 exited unexpectedly status=42"
NOT_STARTED = b"the program was not started"


def call_of(name):
    """A plant's needle: a call of name, whatever its arguments and the line
    around it (D5153)."""
    return re.compile(r"\b%s\([^()]*\)" % name)


# Faults in the kernel's sources: name, what, {file: (text, replacement)}, a
# line that must be there, and what fb_fault must say (None: the program never
# draws, and END must be missing).
FB_PLANTS = [
    ("fb-geometry", "a wrong line length reported",
     {"kernel/drivers/video/fbdev.tkb": (
         "geometry.stride);   // line_length",
         "geometry.stride - 2);")},
     b"first: fb 640 480 4 318 153600\n", "a wrong pixel"),
    ("fb-past-end", "a mapping past the end of the buffer",
     {"kernel/kernel/syscall.tkb": (
         "if (skipped > whole || pages > whole - skipped) {",
         "if (skipped > whole + 1) {"),
      "kernel/mm/device_window.tkb": (
         "if (page >= window.pages) {", "if (page > window.pages + 1) {")},
     b"first: fb failed at 5\n", None),
    ("fb-lost", "writes that never reach their pixels",
     {"kernel/kernel/syscall.tkb": (
         "match framebuffer_frame(skipped + k) {",
         "match framebuffer_frame(whole - 1) {")},
     FB_LINE_SEEN, "a wrong pixel"),
]
PROGRAM_DIR = CORE + "program/"
# Where the program is linked: in the user window (kernel/MEMORY_MAP.md), but
# not at its start, so that an address that the kernel derives from the
# window's start alone is wrong. And the linkers' own choice for riscv32.
PROGRAM_BASE, LOW_BASE = 0x40010000, 0x10000
ET_EXEC, ET_DYN = 2, 3
# The kernel's own line at the first read that waits for a key. It comes after
# the viewer's first prompt.
KERNEL_WAITS = b"\ninteractive shell: uart blocked\n"
# The viewer ends only when it cannot go on.
VIEWER_END = b"init: PID 1 exited unexpectedly status="
# A program ends by its exit, or by reboot(2) as program/calls.tkb does.
POWER_OFF = b"system stop: poweroff (all cores parked)\n"
MOVING_LINES = (b"moving: up\n", b"init: PID 1 exited unexpectedly status=21")
# What program/family.tkb prints, a line for each part that passed (#1563).
FAMILY_LINES = [b"family: %s\n" % part for part in (
    b"fork copies", b"wait refusals", b"wait sleeps", b"forks come back",
    b"fork shares a device", b"a handler returns", b"a handler in a child",
    b"a handler on another stack", b"blocked signals wait",
    b"default actions kill", b"a wait is interrupted",
    b"a child's end is a signal", b"a reservation ends at a trap",
    b"a call without a stack", b"a timer of a day",
    b"records at any address", b"the tick switches", b"pselect6 sleeps")]
# Faults in the kernel's sources: name, what, {file: (text, replacement)}, and
# what the transcript must hold.
USER_ACCESS = "kernel/arch/riscv/kernel/user_access.S"
FAMILY_PLANTS = [
    ("fork-shares", "a fork that leaves private pages writable in both",
     {"kernel/mm/process_image.tkb": (
         "let cow: bool = address_space_pte_is_writable(parent_pte) &&",
         "let cow: bool = false && address_space_pte_is_writable(parent_pte) &&")},
     None),
    ("child-answer", "a child whose clone does not return 0",
     {"kernel/kernel/syscall.tkb": (
         "kernel_syscall_resume_tail(child_frame, 0, span);",
         "kernel_syscall_resume_tail(child_frame, 5, span);")},
     None),
    ("wake-status", "a sleeping waitid that is not told who ended",
     {"kernel/kernel/syscall.tkb": (
         "match syscall_waitid_info_write(resuming, wait4_status_ptr, reaped_pid, end) {",
         "match syscall_waitid_info_write(resuming, wait4_status_ptr, 0, end) {")},
     b"family: fork copies failed at 8\n"),
    ("device-fork", "a fork that copies no device leaf but the return page",
     {"kernel/mm/process_image.tkb": (
         "if (user_pte_is_device(parent_pte)) {",
         "if (user_pte_is_device(parent_pte) &&\n"
         "            leaf_table_index == USER_SPACE_PAGE_COUNT - 1) {")},
     b"family: fork shares a device failed at 3\n"),
    ("lost-register", "a return from a handler that forgets a register",
     {"kernel/arch/riscv/kernel/signal_frame.tkb": (
         "        frame_general_set(here, index, register as usize);",
         "        if (index != 31) { frame_general_set(here, index, register as usize); }")},
     b"family: a handler returns failed at 5\n"),
    ("wide-siginfo", "a siginfo with the offsets of the 64-bit ABI",
     {"kernel/kernel/syscall.tkb": (
         "let pid_at: usize = user_abi_siginfo_pid_offset(user_abi_current());",
         "let pid_at: usize = 16;")},
     b"family: a handler returns failed at 7\n"),
    ("no-return-page", "a process without the page that handlers return to",
     {"kernel/mm/address_space.tkb": (
         "return address_space_device_leaf_write(root, index, leaf);",
         "return AddressSpacePteWriteResult::Written;")},
     b"esr=0x000000000000000c far=0x000000007ffff000"),
    ("mask", "a blocked signal that does not wait",
     {"kernel/kernel/process.tkb": (
         "let available: u64 = process_signals_pending(signals, run) & ~run.signal_mask;",
         "let available: u64 = process_signals_pending(signals, run);")},
     b"family: blocked signals wait failed at 3\n"),
    ("no-default", "a SIGTERM whose default action does nothing",
     {"kernel/kernel/process.tkb": (
         "17 | 23 | 28 | 18 |", "15 | 17 | 23 | 28 | 18 |")},
     b"family: blocked signals wait failed at 9\n"),
    ("write-page", "a page that handlers return to and a program can write",
     # Two changes: a fork makes a leaf's attributes again from what they
     # decode to (#2828), so the writable word must also survive that.
     {"kernel/arch/riscv/mm/user_pte.tkb": [
         ("SV32_USER_RX_FLAGS | SV32_USER_DEVICE_BITS };",
          "0xDF | SV32_USER_DEVICE_BITS };"),
         ("attributes.bits = attributes.bits | (pte & SV32_USER_DEVICE_BITS);",
          "if ((pte & SV32_USER_PERMISSION_MASK) == 0xDF) { attributes.bits = 0xDF; }\n"
          "    attributes.bits = attributes.bits | (pte & SV32_USER_DEVICE_BITS);")]},
     b"family: default actions kill failed at 5\n"),
    ("any-record", "a frame with a record that no one wrote, taken as good",
     {"kernel/arch/riscv/kernel/signal_frame.tkb": (
         "return context.read_ok && context.reserved == 0 && context.end_magic == 0 &&",
         "return context.read_ok && context.reserved == 0 &&")},
     b"family: default actions kill failed at 6\n"),
    ("no-restart", "a wait that SA_RESTART does not start again",
     {"kernel/kernel/syscall.tkb": (
         "if ((interruption.flags & LINUX_SA_RESTART) != 0 &&", "if (false &&")},
     b"family: a wait is interrupted failed at 5\n"),
    ("short-timer", "a timer whose microseconds end at 32 bits",
     {"kernel/kernel/syscall.tkb": (
         "                value_us = value;",
         "                value_us = min(value, 0xFFFFFFFF);")},
     b"family: a timer of a day failed at 4\n"),
    ("no-switch", "a tick in U that keeps the process",
     {"kernel/kernel/tick.tkb": (
         call_of("kernel_process_timer_schedule"),
         "TimerSwitch::Resume(user_frame)")},
     b"family: the tick switches failed at "),
    ("no-timer", "a tick that ends no interval timer",
     {"kernel/kernel/tick.tkb": (
         "    kernel_process_itimer_fire_if_due();",
         "    if (KERNEL_MAX_CORES == 0) { kernel_process_itimer_fire_if_due(); }")},
     b"family: the tick switches failed at 7\n"),
    ("own-mask", "a pselect6 that does not take its own mask",
     {"kernel/kernel/syscall.tkb": (
         "        kernel_process_current_suspend_mask_install(mask);\n"
         "        masked = true;", "")},
     # SIGUSR2 ends the call early: EINTR still, but too much time is left.
     b"family: pselect6 sleeps failed at 16\n"),
    # The call's return would put the mask back too (signal_deliver), so both go.
    ("kept-mask", "a pselect6 that keeps its own mask after a wake",
     {"kernel/kernel/syscall.tkb": [
         ("        if (count != 0) {\n"
          "            if (masked) { kernel_process_current_suspend_mask_restore(); }",
          "        if (count != 0) {"),
         ("            if (at_return == false) { kernel_process_current_suspend_mask_restore(); }\n",
          "")]},
     b"family: pselect6 sleeps failed at 7\n"),
    ("late-timeout", "a pselect6 whose timeout does not end its sleep",
     {"kernel/kernel/syscall.tkb": (
         "if (timed && counter_read() >= deadline) {",
         "if (timed && counter_read() >= deadline + counter_frequency() / 5) {")},
     b"family: pselect6 sleeps failed at 11\n"),
    # QEMU itself refuses these two (#2531).
    ("whole-read", "a user word read whole at any address",
     {USER_ACCESS: ("    or      t0, a0, a1\n", "    mv      t0, a0\n")},
     b"\n" + qemu_alignment.REFUSED),
    ("whole-write", "a user word written whole at any address",
     {USER_ACCESS: ("    or      t0, a0, a1\n", "    mv      t0, a1\n")},
     b"\n" + qemu_alignment.REFUSED),
]
# What program/files.tkb prints, and its faults in the same form.
FILES_LINES = [b"files: %s\n" % part for part in (
    b"a file reads", b"a file's status", b"writes are refused",
    b"a descriptor twice", b"records at any address")]
FILES_PLANTS = [
    ("writable-root", "a read-only disk whose files open for writing",
     {"kernel/arch/riscv/kernel/root_medium.tkb": (
         "-> bool { return true; }", "-> bool { return false; }")},
     b"files: writes are refused failed at 1\n"),
    ("wrong-sector", "a disk in memory that is one block off",
     {BLOCK_MEMORY: ("let start: usize = sector as usize * 512;",
                     "let start: usize = (sector as usize ^ 2) * 512;")},
     b"FAIL riscv32 core: no root file system\n"),
]
# The same for program/exec.tkb, which runs others by path.
EXEC_LINES = [b"exec: %s\n" % part for part in (
    b"a program by its path", b"one that places itself",
    b"refusals leave the caller", b"execs come back")]
EXEC_PLANTS = [
    ("cloexec", "an exec that closes no descriptor",
     {"kernel/kernel/syscall.tkb": (
         "    unified_fd_close_exec_descriptors(kernel_syscall_process_key());\n", "")},
     b"exec: a program by its path failed at 115\n"),
    ("keep-handler", "an exec that keeps the old program's handlers",
     {"kernel/kernel/process.tkb": (
         "            process_signal_actions_exec_reset(\n"
         "                thread_group_signals_locked(guard, current_task));\n", "")},
     b"exec: a program by its path failed at 117\n"),
    ("no-mode", "an exec that does not look at the execute bits",
     {"kernel/kernel/syscall.tkb": (
         "if (syscall_inode_mode_allows(mode, 1) == false) {", "if (false) {")},
     b"exec: refusals leave the caller failed at 3\n"),
]
# The same for program/calls.tkb (#2578, #2573, #2585, #2373 to #2375).
CALLS_LINES = [b"calls: %s\n" % part for part in (
    b"descriptor flags", b"a file system's status", b"user and group ids",
    b"sessions", b"time that was used", b"time since the boot", b"harts",
    b"advice about memory", b"the kernel's log", b"a program by a directory",
    b"waits for a signal", b"calls that are not there",
    b"a thread", b"a thread waits for a word", b"a signal for one thread",
    b"names of threads", b"barriers", b"a process ends with its threads")] + [
    # What sendfile64 wrote stands before the part's own line.
    b"\ninner\nner\ncalls: a file to the terminal\n",
    b"calls: access with flags\n", b"calls: sockets without a network\n",
    b"calls: a reboot refused\n"]
USER_ABI_LAYOUT = "kernel/lib/user_abi_layout.tkb"
CALLS_PLANTS = [
    ("wide-statfs", "a struct statfs64 whose first two fields have 64 bits",
     {USER_ABI_LAYOUT: ("    return 2 * user_abi_word_bytes(abi);\n}\n\n"
                        "inline fn user_abi_statfs_name_offset",
                        "    return 16;\n}\n\ninline fn user_abi_statfs_name_offset")},
     b"calls: a file system's status failed at "),
    ("short-fsid", "a file system's id cut to 32 bits",
     {"kernel/fs/ext2/ext2.tkb": (
         "fsid = fsid ^ (low | (high << 32));",
         "fsid = fsid ^ (((low | (high << 32)) as usize) as u64);")},
     b"calls: a file system's status failed at 5\n"),
    ("wide-usage", "a struct rusage whose microseconds are 8 bytes from the seconds",
     {"kernel/kernel/syscall.tkb": (
         "        offset + user_abi_word_bytes(user_abi_current()), micros));",
         "        offset + 8, micros));")},
     b"calls: time that was used failed at 3\n"),
    ("wide-mask", "an affinity mask of 64 bits",
     {"kernel/kernel/syscall.tkb": (
         "    if (number == AARCH64_NR_SCHED_GETAFFINITY) {\n"
         "        let mask_bytes: usize = user_abi_word_bytes(user_abi_current());",
         "    if (number == AARCH64_NR_SCHED_GETAFFINITY) {\n"
         "        let mask_bytes: usize = 8;")},
     b"calls: harts failed at 3\n"),
    ("wide-nsec", "a tv_nsec whose padding is read",
     {USER_ABI_LAYOUT: (
         "inline fn user_abi_timespec_nanoseconds_bytes(abi: UserAbi) -> usize {\n"
         "    return user_abi_word_bytes(abi);",
         "inline fn user_abi_timespec_nanoseconds_bytes(abi: UserAbi) -> usize {\n"
         "    return 8;")},
     b"calls: waits for a signal failed at 2\n"),
    ("access-flags", "an rv32 table that maps faccessat2 to faccessat, which has no flags",
     {"kernel/lib/syscall_number_rv32.tkb": ("    439, 439 ", "    439, 48 ")},
     b"calls: access with flags failed at 5\n"),
    ("no-tls", "a thread that keeps its maker's thread pointer",
     {"kernel/arch/riscv/kernel/arch_frame.tkb": (
         "    frame_general_set(frame, 4, value);\n}",
         "    frame_general_set(frame, 5, value);\n}")},
     b"calls: a thread failed at 3\n"),
    ("stay-on", "a power-off that answers 0 and goes on",
     {"kernel/kernel/syscall.tkb": (
         '            return syscall_system_stop(bs"system stop: poweroff (all cores parked)\\n");',
         "            return SyscallAction::Resume(0);")},
     VIEWER_END + b"100"),
]
# The neutral production boot (#1841): its own lines, then those of exec.tkb. A
# hart that no one starts is reported by kernel/init/secondary_boot.tkb.
PRODUCTION_LINES = [
    b"smp bringup: core1 not present\n", b"smp bringup: core3 not present\n",
    b"rootfs image: ext2 /bin/busybox.static ready\n"] + EXEC_LINES
PRODUCTION_PLANTS = [
    ("no-root", "a production boot whose root device is absent",
     {"kernel/platform/soc_i9/boot.tkb": (
         "match virtio_block_device_ext2() {", "match usb_mass_storage_block_device() {")},
     b"block device: none, no root filesystem\n"),
    ("other-init", "a production boot that starts another file as PID 1",
     {"kernel/init/exec.tkb": (
         'mount, bs"bin/busybox.static", metadata)', 'mount, bs"bin/second", metadata)')},
     VIEWER_END),
]
PROGRAM_FILE = os.path.join(ROOT, "kernel", "build", "riscv32_core", "program.elf")
ROOT_FILE = os.path.join(ROOT, "kernel", "build", "riscv32_core", "root.ext2")
# The same with the slides alone, for the SoC.
SLIDES_ROOT_FILE = os.path.join(ROOT, "kernel", "build", "riscv32_core", "slides.ext2")
# The files, and program/exec.tkb at the path that the kernel starts PID 1 from.
PRODUCTION_ROOT_FILE = os.path.join(ROOT, "kernel", "build", "riscv32_core", "production.ext2")
VIEWER_FILE = os.path.join(ROOT, "kernel", "build", "riscv32_core", "viewer.elf")
TIMEOUT = 60.0
# The SoC (--soc): the slides root in takibi-hardware's Verilator simulation.
SOC_LANE = "riscv32-core-soc-slides"
SOC_PROGRAM_MAIN = CORE + "soc_i9_program.tkb"
SOC_RUN = CORE + "soc_i9_run.tkb"  # what the two roots share
SLIDES_FILE = os.path.join(ROOT, "kernel", "build", "slides", "core.tks")
# Boot and the five draws take about 412 million cycles in the
# simulator (measured with a wider limit; the board's time stamps gave 349
# million, which was too low, #2517); a run that needs much more is a finding, not a
# reason for a higher limit. The simulator does 0.115 to 0.13 million a second.
SOC_CYCLES = 500000000
SOC_TIMEOUT = 6000.0
# The program on the SoC (soc_i9_program.tkb): the driver that decodes the
# HDMI pins, what it links from the pinned takibi-hardware checkout, and a
# cycle bound. Both keys are typed as soon as the program has its geometry.
SCREEN_SOURCE = CORE + "soc_screen.ml"
SCREEN_DUNE = """(executable
 (name soc_screen)
 (libraries soc soc_bench soc_model fb dvi dvi_bench testlib hardcaml
  hardcaml_verilator stdio))
"""
SCREEN_CYCLES = 300000000  # a limit; the run takes 193 million
SCREEN_PROMPT = FB_LINE_SEEN.strip().decode()
# The kernel stacks that core_boot.tkb overflows when the DTB asks (#2501):
# number, what, the report's name for it. Then the lines of the two controls: a
# trap entry that does not look at sp comes out below the guard page, its frames
# written over what lies there, and reports some other fault from there.
OVERFLOWS = [(1, "the boot stack", b"below the boot stack\n"),
             (2, "a process's kernel stack", b"below a process kernel stack\n")]
OVERFLOW_FROM = b"riscv stack overflow: hart=0 sp="
OVERFLOW_REPORT = b"kernel stack: OVERFLOW at exception entry (issue #377) sp="
WROTE_THROUGH = b"a stack overflow wrote through the guard page\n"
STACK_SYMBOLS = "kernel/kernel/stack_symbols.tkb"
KERNEL_TRAP = "kernel/arch/riscv/kernel/kernel_trap.S"
# The trap entry's stack guard is the compiler's; the control declares none.
TRAP_DECLARATION = "kernel/arch/riscv/kernel/kernel_trap.tkb"
STACK_GUARD = """    stack_guard_shift: KERNEL_STACK_SHIFT;
    stack_guard_stack: overflow_stack_top;
    stack_guard_handler: riscv_stack_overflow;
"""
# GitHub issue #2063: what the generated entry did for a trap from U with sp 0,
# done by the dispatch that it calls: the program's tp stays.
SPLIT = "riscv_trap_split:\n"
KEPT_TP = (SPLIT + "    lw      t0, 4(a0)\n    bnez    t0, 9f\n"
           "    lw      tp, 12(a0)\n9:\n")
WRONG_HART = b"family: a reservation ends at a trap\n"
ENTRY = "kernel/arch/riscv/boot/entry.S"
PREEMPT_CLEAR = "    sw    zero, -16(t0)\n"
PREEMPT_STOP = b"riscv invariant stop: origin=1 "
NOT_NAMED = b"riscv exception: scause="
# The queued log transmission (#2581): name, what, the kernel's files.
LOG_PLANTS = [
    ("no-log-queue", "a boot that does not arm the log's queue",
     {"kernel/arch/riscv/kernel/idle_wait.tkb": (
         "    kernel_log_tx_activate();\n", "")}),
    ("held-output", "a crash report that leaves the queued output unsent",
     {"kernel/arch/riscv/kernel/exception_evidence.tkb": (
         '    riscv_evidence_console();\n    ddb_puts(bs"riscv stack overflow: hart=");',
         '    ddb_puts(bs"riscv stack overflow: hart=");')}),
]
PLANTS = [
    # name, what, the text to replace, its replacement, the FAIL line's
    # reason (None: the kernel cannot say), the PASS line that must be gone
    ("no-reset", "a table that is not reset",
     "    kernel_process_execution_reset();\n    let after_records",
     "    let after_records", b"the reset kept a stack slot", PASS),
    ("few-slots", "a slot count left low",
     "    stack_window_open(open);\n", "",
     b"the pages did not run out first", PASS),
    ("no-sleep", "an idle hart that never sleeps",
     "    atomic_word_fetch_add(&core_passes, 1);\n",
     "    atomic_word_fetch_add(&core_passes, 1);\n    interrupt_notify();\n",
     b"the idle hart did not sleep", PASS_KEY),
    ("deaf", "a UART receive interrupt left off",
     "    irq_uart_rx_unmask();\n", "", None, PASS_KEY),
    ("lost-key", "a received byte that the terminal is not given",
     "    kernel_uart_rx_isr(received);\n", "", None, PROGRAM_KEYS[0]),
]


def program_link(objects, elf, flags, kind):
    """The bytes of a linked program, whose e_type must be kind."""
    # -z text: no relocation is left for a loader, since there is none.
    harness.run(["ld.lld-20"] + flags + [
        "-z", "text", "-z", "norelro", "-z", "max-page-size=4096",
        "--strip-all"] + objects + ["-o", elf])
    relocations = subprocess.run(
        ["llvm-readelf-20", "--relocations", elf], check=True,
        capture_output=True, text=True).stdout
    with open(elf, "rb") as f:
        data = f.read()
    if "R_RISCV" in relocations or data[16] != kind:
        raise SystemExit("FAIL %s: %s has type %d and these relocations:\n%s"
                         % (LANE, elf, data[16], relocations))
    return data


def program_object(takibi, name, out):
    """The object of PROGRAM_DIR's Takibi program name."""
    source, obj = PROGRAM_DIR + name + ".tkb", os.path.join(out, name + ".o")
    harness.run([takibi, source, "--target", harness.TRIPLE, "--features",
                 "+m,+a", "--check-unused-file", source,
                 "--external-entry", "program_main"]
                + (["--external-entry", "thread_run"] if name == "calls" else [])
                + ["-o", obj])
    return obj


def program_build(takibi, out):
    """{name: bytes} of the programs, static ELF32 files: first.tkb by the base it
    is linked at, moving.S by None, the others at PROGRAM_BASE; and of the root
    file system with slides_deck(), "root". The kernel's roots embed the first,
    the viewer and the root file system."""
    os.makedirs(out, exist_ok=True)
    first, viewer, family, files, runs, second, calls = [
        program_object(takibi, name, out)
        for name in ("first", "viewer", "family", "files", "exec", "second", "calls")]
    start, moving, handler = [os.path.join(out, name + ".s.o")
                              for name in ("start", "moving", "family")]
    for name, obj in (("start", start), ("moving", moving), ("family", handler)):
        harness.assemble(os.path.join(ROOT, PROGRAM_DIR, name + ".S"), obj)

    def fixed(obj, name, base, *more):
        return program_link([start, obj, *more], os.path.join(out, name + ".elf"), [
            "-static", "-z", "separate-code", "--image-base=%#x" % base], ET_EXEC)
    programs = {base: fixed(first, "first-%x" % base, base)
                for base in (PROGRAM_BASE, LOW_BASE)}
    programs["viewer"] = fixed(viewer, "viewer", PROGRAM_BASE)
    programs["family"] = fixed(family, "family", PROGRAM_BASE, handler)
    programs["files"] = fixed(files, "files", PROGRAM_BASE)
    programs["exec"] = fixed(runs, "exec", PROGRAM_BASE)
    programs["calls"] = fixed(calls, "calls", PROGRAM_BASE, handler)
    programs["second"] = fixed(second, "second", PROGRAM_BASE)
    programs["second-low"] = fixed(second, "second-low", LOW_BASE)
    programs[None] = program_link([moving], os.path.join(out, "moving.elf"),
                                  ["-pie", "--no-dynamic-linker"], ET_DYN)
    # write_file: two lanes of one tree may build at once.
    slides.write_file(PROGRAM_FILE, programs[PROGRAM_BASE])
    # As long as the longest of OTHERS, so that each fits in its place.
    programs["viewer"] = programs["viewer"].ljust(
        max(len(programs[name]) for name, _, _ in OTHERS), b"\0")
    slides.write_file(VIEWER_FILE, programs["viewer"])
    deck = slides.pack_deck(slides_deck())
    slides.write_file(SLIDES_FILE, deck)
    programs["root"] = slides_root(out, deck, programs)
    slides.write_file(ROOT_FILE, programs["root"])
    slides.write_file(SLIDES_ROOT_FILE, slides_root(out, deck))
    slides.write_file(PRODUCTION_ROOT_FILE, root_image(
        out, root_files(programs) + [("/bin/busybox.static", 0o755, programs["exec"])]))
    return programs


def data_file():
    """/data of the root file system, as program/files.tkb expects it."""
    return bytes((at * 31 + (at >> 8) + 7) & 0xFF for at in range(14000))


def root_image(out, files):
    """The bytes of an ext2 image. files: path, mode and bytes, or None for a
    directory, parents first. The same input gives the same bytes: every time,
    UUID and hash seed is fixed. Two builds of it are compared."""
    # 1 KiB blocks: the data, a block for each 256 that hold it, one a file for
    # its last piece or its directory, and what the file system itself needs.
    data = sum(len(data or b"") for _, _, data in files)
    blocks = data // 1024 + data // 262144 + 3 * len(files) + 32
    image = root_image_once(out, files, blocks)
    if root_image_once(out, files, blocks) != image:
        raise SystemExit("FAIL %s: two builds of the root file system differ" % LANE)
    return image


def root_image_once(out, files, blocks):
    path = os.path.join(out, "root.ext2")
    uuid = "00000000-0000-0000-0000-000000001563"
    env = dict(os.environ, E2FSPROGS_FAKE_TIME="1700000000")
    with open(path, "wb") as f:
        f.truncate(1024 * blocks)
    subprocess.run(["mke2fs", "-q", "-t", "ext2", "-b", "1024", "-I", "128", "-N", "32",
                    "-m", "0", "-O", "none", "-F", "-U", uuid, "-E", "hash_seed=" + uuid,
                    path, str(blocks)], check=True, env=env, capture_output=True)
    commands = []
    for n, (name, mode, data) in enumerate(files):
        if data is None:
            commands.append("mkdir %s" % name)
        else:
            source = os.path.join(out, "root-file-%d" % n)
            with open(source, "wb") as f:
                f.write(data)
            commands.append("write %s %s" % (source, name))
        commands += ["set_inode_field %s mode 0%o" % (
                         name, (0o040000 if data is None else 0o100000) | mode)]
        commands += ["set_inode_field %s %s 1700000000" % (name, field)
                     for field in ("atime", "ctime", "mtime")]
        commands += ["set_inode_field %s %s 0" % (name, field)
                     for field in ("uid", "gid")]
    done = subprocess.run(["debugfs", "-w", "-f", "-", path], check=True, env=env,
                          input="".join(c + "\n" for c in commands).encode(),
                          capture_output=True)
    # debugfs exits with 0 whatever a command answered; its banner is one line.
    said = done.stderr.decode().splitlines()[1:]
    checked = subprocess.run(["e2fsck", "-fn", path], capture_output=True)
    if said or checked.returncode:
        raise SystemExit("FAIL %s: the root file system: %s %s"
                         % (LANE, said, checked.stdout.decode()))
    with open(path, "rb") as f:
        return f.read()


def root_files(programs):
    """The files that program/files.tkb and program/exec.tkb name. After moving
    in /bin come the ones that execve must refuse, though they may be executed."""
    second = programs["second"]
    return [("/data", 0o644, data_file()), ("/dir", 0o755, None),
            ("/dir/inner", 0o644, b"inner\n"), ("/bin", 0o755, None),
            ("/bin/second", 0o755, second), ("/bin/moving", 0o755, programs[None]),
            ("/bin/text", 0o755, b"no program\n"), ("/bin/empty", 0o755, b""),
            ("/bin/low", 0o755, programs["second-low"]),
            ("/bin/wraps", 0o755, last_segment(second, 0xFFFFF000)),
            ("/bin/large", 0o755, last_segment(second, 0x700000)),
            ("/bin/wide", 0o755, second[:4] + b"\2" + second[5:])]


def slides_root(out, deck, programs=None):
    """The root file system of a viewer's image; programs: with the files of the
    other programs that take its place."""
    return root_image(out, [("/slides.tks", 0o644, deck)]
                      + (root_files(programs) if programs else []))


def last_segment(program, bytes_in_memory):
    """The program with another p_memsz in its last PT_LOAD."""
    data = bytearray(program)
    table, count = data[28] | data[29] << 8, data[44]
    last = [at for at in range(table, table + 32 * count, 32) if data[at] == 1][-1]
    data[last + 20:last + 24] = bytes_in_memory.to_bytes(4, "little")
    return bytes(data)


def wrapping_program(program):
    """The program with its last PT_LOAD so long that its end wraps 2^32: the
    kernel's sum would be under the segment's start. Only a 32-bit kernel can
    make that mistake, so linux_user/elf32_validate cannot show it."""
    return last_segment(program, 0xFFFFF000)


def other_program_image(elf, name, program, other):
    """The linked kernel with other in place of program, bytes embedded in it."""
    with open(elf, "rb") as f:
        image = f.read()
    if image.count(program) != 1 or len(other) > len(program):
        raise SystemExit("FAIL %s: no single place for %s in %s"
                         % (LANE, name, elf))
    path = "%s.%s" % (elf, name)
    with open(path, "wb") as f:
        f.write(image.replace(program, other.ljust(len(program), b"\0")))
    return path


def fb_picture():
    """The pixels and the palette that program/first.tkb draws."""
    def colour(x, y):
        return (x + 3 * y + ((x * y) >> 6)) & 15
    pixels = bytes(colour(x, y) | colour(x + 1, y) << 4
                   for y in range(FB_HEIGHT) for x in range(0, FB_WIDTH, 2))
    palette = [17 * k << 16 | 17 * (15 - k) << 8 | 17 * (5 * k & 15)
               for k in range(16)]
    return pixels, palette


def fb_fault(registers, window, rest, picture=None):
    """What is wrong with the device's memory, or None. rest: what lay past the
    picture before the boot. picture: the pixels and the palette it must hold,
    by default the first program's."""
    pixels, palette = picture or fb_picture()

    def word(offset):
        return int.from_bytes(registers[offset:offset + 4], "little")
    if len(registers) != FB_REGISTERS or len(window) != FB_WINDOW:
        return "short memory"
    if word(FB_CTRL) != 1:
        return "the output is not on: CTRL %#x" % word(FB_CTRL)
    for k, want in enumerate(palette):
        if word(FB_PALETTE + 4 * k) != want:
            return "a wrong palette entry %d: %06x, not %06x" % (
                k, word(FB_PALETTE + 4 * k), want)
    if window[:FB_BYTES] != pixels:
        at = next(i for i in range(FB_BYTES) if window[i] != pixels[i])
        return ("a wrong pixel: the first of %d bytes is that of (%d, %d), "
                "%02x, not %02x" % (
                    sum(a != b for a, b in zip(window, pixels)),
                    at % FB_LINE * 2, at // FB_LINE, window[at], pixels[at]))
    if window[FB_BYTES:] != rest:
        return "a write past the picture"
    return None


def ppm(pixels, palette):
    """What a display shows of the pixels; palette: 16 colours, 3 bytes each."""
    return b"P6 %d %d 255\n" % (FB_WIDTH, FB_HEIGHT) + b"".join(
        palette[byte & 15] + palette[byte >> 4] for byte in pixels)


def fb_image(path, registers, window, rest):
    """The device's memory as a display would show it, for a person."""
    palette = [registers[at:at + 3][::-1] for at in range(
        FB_PALETTE, FB_PALETTE + 64, 4)]
    with open(path, "wb") as f:
        f.write(ppm(window[:FB_BYTES], palette))


def frame_fault(frame):
    """What is wrong with a frame that the HDMI pins sent, or None."""
    pixels, palette = fb_picture()
    want = ppm(pixels, [colour.to_bytes(3, "big") for colour in palette])
    if frame == want:
        return None
    if len(frame) != len(want):
        return "a wrong size"
    head = len(want) - 3 * FB_WIDTH * FB_HEIGHT
    bad = [i for i in range(FB_WIDTH * FB_HEIGHT)
           if frame[head + 3 * i:head + 3 * i + 3]
           != want[head + 3 * i:head + 3 * i + 3]]
    if not bad:
        return "a wrong header"
    at = head + 3 * bad[0]
    return "a wrong pixel: the first of %d is (%d, %d), %s, not %s" % (
        len(bad), bad[0] % FB_WIDTH, bad[0] // FB_WIDTH,
        frame[at:at + 3].hex(), want[at:at + 3].hex())


def planted_texts(files):
    """{path: text} of a plant's files, {path: (needle, replacement)}, or a
    list of such pairs. A needle is a text, found whatever its layout, or a
    pattern (call_of)."""
    texts = {}
    for path, changes in files.items():
        with open(os.path.join(ROOT, path)) as f:
            source = f.read()
        for needle, plant in changes if isinstance(changes, list) else [changes]:
            try:
                if isinstance(needle, re.Pattern):
                    source, found = needle.subn(lambda _, plant=plant: plant, source)
                    if found != 1:
                        raise AnchorCountError(str(found))
                else:
                    source = layout_replace_once(source, needle, plant)
            except AnchorCountError as count:
                raise SystemExit("FAIL %s-controls: %r not once but %s times in %s"
                                 % (LANE, needle, count, path)) from None
        texts[path] = source
    return texts


def core_plants():
    """[(name, files)] of the plants that need the core compiled again."""
    # riscv_stack_overflow is then nobody's callee: the plant removes it too.
    with open(os.path.join(ROOT, TRAP_DECLARATION)) as f:
        handler = re.search(r"fn riscv_stack_overflow\(.*?\n}\n", f.read(), re.S)
    if handler is None:
        raise SystemExit("FAIL %s-controls: no riscv_stack_overflow in %s"
                         % (LANE, TRAP_DECLARATION))
    return [(name, files) for name, _, files, _, _ in FB_PLANTS] + [
        (name, files) for name, _, files in LOG_PLANTS] + [
        ("no-guard", {STACK_SYMBOLS: ("return pa >= low &&", "return pa > high &&")}),
        ("no-stack-test", {TRAP_DECLARATION: [(STACK_GUARD, ""), (handler.group(), "")]})]


def all_plants():
    """[(name, files)] of every fault that is planted in a tracked file:
    check_riscv32_core_plants.py asks in langcheck that each still applies, and
    plants_fit before a build."""
    return ([(plant[0], {MAIN: (plant[2], plant[3])}) for plant in PLANTS]
            + core_plants()
            + [(plant[0], plant[2]) for _, plants, _ in OTHERS for plant in plants]
            + [(name, files) for name, _, files, _ in PRODUCTION_PLANTS]
            + [(name, files) for name, _, files in ASM_PLANTS] + [("soc-deaf", DEAF)])


def plants_fit():
    """Every plant finds its text once. It takes no build, so the compile-only
    lane asks too: a moved line shows there and not in the controls (D5153)."""
    plants = all_plants()
    for _, files in plants:
        planted_texts(files)
    return len(plants)


def planted_tree(tmp, planted):
    """This checkout as symlinks, but the files of planted, {path: text}. tmp
    is outside the checkout: dune refuses a kernel/build that leads back to
    itself."""
    tree = os.path.join(tmp, "tree")
    real = {""}
    for path in planted:
        parts = path.split("/")
        real.update("/".join(parts[:n]) for n in range(1, len(parts)))
    for here in sorted(real):
        os.mkdir(os.path.join(tree, here))
        for name in os.listdir(os.path.join(ROOT, here)):
            path = os.path.join(here, name)
            if path not in real and path not in planted:
                os.symlink(os.path.join(ROOT, path), os.path.join(tree, path))
    for path, text in planted.items():
        with open(os.path.join(tree, path), "w") as f:
            f.write(text)
    return tree


def compile_core(takibi, out, main, cwd=ROOT):
    """The takibi step of an image: the core with the root main."""
    core = [BLOCK_MEMORY if path == BLOCK_ABSENT and main in ROOTS_WITH_FILES
            else path for path in compile_check.CORE_SET]
    os.makedirs(out, exist_ok=True)
    obj = os.path.join(out, "core.o")
    command = [takibi] + core + [
        path for path in (CORE + "standin.tkb",) if main != PRODUCTION_MAIN] + [
        "kernel/arch/riscv/lib/int64.tkb", main, "--target", harness.TRIPLE, "--arch-dir", compile_check.ARCH_DIR,
        "--features", "+m,+a", "--regions", "--check-unused-file", main,
        "-o", obj, "--facts", obj + ".facts"] + harness.caller_rules(main)
    for entry in ENTRIES:
        command += ["--external-entry", entry]
    harness.run(command, cwd)
    return obj


def build(takibi, out, main_text=None, main=MAIN, soc=False, cwd=ROOT,
          obj=None, asm=None):
    """The linked ELF; for the SoC the flat image its boot ROM copies. obj: a
    compiled core to link, asm: {ENTRY or KERNEL_TRAP: another text}."""
    os.makedirs(out, exist_ok=True)
    if main_text is not None:
        main = os.path.relpath(os.path.join(out, "planted_main.tkb"), ROOT)
        with open(os.path.join(ROOT, main), "w") as f:
            f.write(main_text)
    obj = obj or compile_core(takibi, out, main, cwd)
    objects = []
    for source in ([ENTRY, KERNEL_TRAP]
                   + compile_check.ARCH_ASM + [CORE + "core_probe.S"]
                   + ([harness.SOC_HEADER] if soc else [])):
        name = os.path.splitext(os.path.basename(source))[0] + ".o"
        objects.append(os.path.join(out, name))
        path = os.path.join(ROOT, source)
        if source in (asm or {}):
            path = os.path.join(out, "planted_" + os.path.basename(source))
            with open(path, "w") as f:
                f.write(asm[source])
        harness.assemble(path, objects[-1])
    elf = os.path.join(out, "core.elf")
    harness.run(["ld.lld-20", "-T", os.path.join(ROOT, CORE, "link_core_soc_i9.ld" if soc
                                               else "link_core_qemu.ld")]
                + objects + [obj, "-o", elf])
    # GitHub issue #1676: the sret path and assembly entries, on the image.
    harness.run([sys.executable, os.path.join(
        ROOT, "scripts", "buildcheck_riscv32_asm_invariants.py"), elf,
        "--takibi-object", obj, "--asm-entries", ASM_ENTRIES, "--trap-entry",
        harness.TRAP_ENTRY, "--wfi-symbols", WFI_SYMBOLS] + objects)
    if soc:
        image = os.path.join(out, "kernel.bin")
        harness.run(["llvm-objcopy-20", "-O", "binary", elf, image])
        return image
    return elf


def slides_deck():
    """The file TAKIBI_SLIDES names, or the test slides, embedded next."""
    given = os.environ.get("TAKIBI_SLIDES")
    if not given:
        return slides.test_deck()
    with open(given, "rb") as f:
        return slides.read_deck(f.read(), given)


def compile_only(takibi, out):
    plants = plants_fit()
    program_build(takibi, os.path.join(out, "program"))
    roots = {"kernel": MAIN, "slides-qemu": SLIDES_QEMU_MAIN,
             "slides": SLIDES_MAIN, "soc-program": SOC_PROGRAM_MAIN,
             "production": PRODUCTION_MAIN}
    with concurrent.futures.ThreadPoolExecutor() as pool:
        list(pool.map(lambda root: compile_core(
            takibi, os.path.join(out, root[0]), root[1]), roots.items()))
    report_pass("riscv32-core-compile", "the riscv32 core compiles with each "
                "of its roots, and so do its programs; %d planted faults find "
                "their text" % plants, compiles=len(roots) + 7)
    return 0


def slides_build(takibi, out, cwd=ROOT):
    """The SoC's image with the viewer; scripts/fpga_i9.sh calls it too."""
    program_build(takibi, os.path.join(out, "program"))
    return build(takibi, out, main=SLIDES_MAIN, soc=True, cwd=cwd)


def slides_lines(deck):
    """What SLIDES_TYPED leads to, from the slide file alone."""
    lines = b""
    for draw, number in enumerate(
            [1] + [n for _, n in harness.SLIDES_TYPED], 1):
        lines += b"slide %d/%d draw %d sum %08x\n> \n" % (
            number, len(deck.slides), draw,
            slides.shown_sum(deck.shape, deck.slides[number - 1]))
    # The simulator stops at the last slide's line, before its prompt.
    return lines[:-len(b"> \n")]


def hardware_run(hardware, script, args, **options):
    """A bash script in the hardware toolchain's environment, which does not
    reach this repository's builds; "$1" is the checkout."""
    return subprocess.run(
        ["bash", "-c", "unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS "
         "MAKELEVEL OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH "
         'OCAML_TOPLEVEL_PATH; cd "$1" && eval "$(scripts/toolchain.sh env)" '
         "&& " + script, "soc-screen", hardware] + args,
        stdin=subprocess.DEVNULL, capture_output=True, **options)


def hardware_build(hardware, out, source, dune, others=()):
    """The program of an OCaml source of this repository, built with the dune
    file's text dune against the checkout's libraries, and others, targets of the
    checkout itself, as files in out. It is done in a workspace of symlinks
    outside both checkouts: neither gets a file."""
    os.makedirs(out, exist_ok=True)
    name = os.path.splitext(os.path.basename(source))[0] + ".exe"
    targets = ["own/" + name] + list(others)
    with tempfile.TemporaryDirectory(prefix="soc-screen-") as tmp:
        for part in ("dune-project", "ip", "models", "testlib") + (("sw",) if others else ()):
            os.symlink(os.path.join(hardware, part), os.path.join(tmp, part))
        own = os.path.join(tmp, "own")
        os.mkdir(own)
        shutil.copy(os.path.join(ROOT, source), own)
        with open(os.path.join(own, "dune"), "w") as f:
            f.write(dune)
        done = hardware_run(hardware, 'cd "$2" && dune build --root . "${@:3}"',
                            [tmp] + ["./" + target for target in targets])
        if done.returncode:
            sys.stderr.write((done.stdout + done.stderr).decode(errors="replace"))
            raise SystemExit("FAIL: %s does not build" % source)
        for target in targets:
            path = os.path.join(out, os.path.basename(target))
            if os.path.exists(path):
                os.remove(path)
            shutil.copy(os.path.join(tmp, "_build", "default", target), path)
    return os.path.join(out, name)


def screen_build(hardware, out):
    return hardware_build(hardware, out, SCREEN_SOURCE, SCREEN_DUNE)


def screen_boot(hardware, exe, image):
    """(refusal or None, UART text, frame or None, seconds) of the SoC program
    image, up to the first whole frame after the program's end."""
    from run_riscv32_bare_qemutest import lockstep_line
    frame = image + ".ppm"
    if os.path.exists(frame):
        os.remove(frame)
    start = time.monotonic()
    try:
        done = hardware_run(
            hardware, 'exec "$2" "${@:3}"',
            [exe, os.path.join(hardware, "_build/default/sw/linux/boot/boot.bin"),
             os.path.join(hardware, "build/linux/boot/soc.dtb"), image,
             "--until", END.decode(), "--frame", frame, "--max",
             str(SCREEN_CYCLES), "--cache", os.path.join(os.path.dirname(exe), "model"),
             "--prompt", SCREEN_PROMPT, "--input", b"".join(KEYS).decode()],
            timeout=SOC_TIMEOUT)
    except subprocess.TimeoutExpired as e:
        return ("simulator did not finish within %.0fs" % SOC_TIMEOUT,
                e.stdout or b"", None, SOC_TIMEOUT)
    seconds = time.monotonic() - start
    with open(image + ".sim.log", "wb") as f:
        f.write(done.stdout + b"\n--- stderr ---\n" + done.stderr)
    # The model's build prints first.
    text = done.stdout.replace(b"\r", b"")
    text = text[max(0, text.find(b"takibi kernel: ")):]
    lockstep = lockstep_line(done.stderr)
    if done.returncode or b"[sim] OK" not in done.stderr or lockstep is None:
        return ("simulator exit %d: %s" % (
            done.returncode, " | ".join(done.stderr.decode(
                errors="replace").strip().splitlines()[-3:])), text, None, seconds)
    print(lockstep)
    with open(frame, "rb") as f:
        return None, text, f.read(), seconds


def soc_program(takibi, out, controls):
    """/dev/fb0 on the SoC: whether the program's picture leaves the chip."""
    from run_riscv32_bare_qemutest import hardware_checkout
    hardware = hardware_checkout()
    program_build(takibi, os.path.join(out, "program"))
    exe = screen_build(hardware, os.path.join(out, "screen"))
    name, what, files, line, fault = [p for p in FB_PLANTS if p[0] == "fb-lost"][0]
    runs = [(None, build(takibi, os.path.join(out, "soc-program"),
                         main=SOC_PROGRAM_MAIN, soc=True))]
    if controls:
        with tempfile.TemporaryDirectory(prefix="riscv32-core-") as tmp:
            runs.append((what, build(
                takibi, os.path.join(out, "soc-" + name), main=SOC_PROGRAM_MAIN,
                soc=True, cwd=planted_tree(tmp, planted_texts(files)))))
    for plant, image in runs:
        bad, text, frame, seconds = screen_boot(hardware, exe, image)
        sys.stdout.write(text.decode(errors="replace") + "\n")
        seen = None if bad else frame_fault(frame)
        if not bad and (FAIL in text or not all(
                want in text for want in (MODE, PROGRAM_UP, line) + PROGRAM_KEYS + (END,))):
            bad = "a required line is missing or a FAIL line is there"
        if bad or (seen or "").startswith(fault) != (plant is not None) or (
                plant is None and seen):
            print("FAIL %s: %s: %s" % (SOC_LANE, plant or "/dev/fb0", bad or (
                "the HDMI pins sent " + (seen or "the right picture"))),
                  file=sys.stderr)
            return False
        print("control: %s: refused: %s" % (plant, seen) if plant else
              "/dev/fb0: the HDMI pins sent the program's picture to the pixel "
              "in %.2fs" % seconds)
        sys.stdout.flush()
    return True


def main_soc(takibi, out, controls):
    from run_riscv32_bare_qemutest import OUT_OF_CYCLES, WRONG_LINES, boot_soc
    if not soc_program(takibi, out, controls):
        return 1
    typed = "".join(keys + "\\r" for keys, _ in harness.SLIDES_TYPED)
    kernel = slides_build(takibi, os.path.join(out, "kernel"))
    want = slides_lines(slides.test_deck())

    def sim(image, lines, stop=None, cycles=SOC_CYCLES):
        return boot_soc(image, lines, SOC_TIMEOUT, fb=True, max_cycles=cycles,
                        typed=typed, stop=stop, besides=KERNEL_WAITS)
    bad, text, seconds = sim(kernel, want)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (SOC_LANE, bad), file=sys.stderr)
        return 1
    if not controls:
        report_pass(SOC_LANE, "a program in U drew through /dev/fb0 and the "
                    "SoC's HDMI pins sent its picture; the viewer in U drew "
                    "three slides, changed by typed keys, and read back the "
                    "pixels that the slide file holds, in "
                    "%.2fs" % seconds, boots=2)
        return 0
    with tempfile.TemporaryDirectory(prefix="riscv32-core-") as tmp:
        deaf = slides_build(takibi, os.path.join(out, "deaf"), planted_tree(
            tmp, planted_texts(DEAF)))
    first = want.split(b"\n", 1)[0] + b"\n"
    wrong = first[:-2] + (b"0" if first[-2:-1] != b"0" else b"1") + b"\n"
    for what, image, lines, stop, refusal in (
            ("a wrong expected sum", kernel, wrong, first, WRONG_LINES),
            ("a UART receive interrupt left off", deaf, want, None,
             OUT_OF_CYCLES)):
        bad, text, _ = sim(image, lines, stop)
        if (bad is None or not bad.startswith(refusal)
                or first.rstrip() not in text):
            print("FAIL %s-controls: %s: %s" % (SOC_LANE, what,
                                                bad or "accepted"),
                  file=sys.stderr)
            return 1
        print("control: %s: refused" % what)
    report_pass(SOC_LANE + "-controls", "a wrong sum, a deaf UART and writes "
                "to /dev/fb0 that never reach their pixels are refused", boots=5)
    return 0


def soc_dtb(uart_source=1, overflow=None):
    """The nodes and numbers of takibi-hardware's models/soc_model/src/gen.ml
    (read at its commit 5ca9c34) that this kernel looks at, as a blob. overflow: a number of OVERFLOWS, in
    a node of this test's own."""
    b = Builder()
    cells = b.cells
    b.begin("")
    b.prop("#address-cells", cells(1))
    b.prop("#size-cells", cells(1))
    b.prop("compatible", b"takibi-hardware,soc\0")
    b.begin("cpus")
    b.prop("#address-cells", cells(1))
    b.prop("#size-cells", cells(0))
    b.prop("timebase-frequency", cells(1000000))
    b.begin("cpu@0")
    b.prop("device_type", b"cpu\0")
    b.prop("reg", cells(0))
    b.prop("compatible", b"riscv\0")
    b.begin("interrupt-controller")
    b.prop("#interrupt-cells", cells(1))
    b.prop("interrupt-controller", b"")
    b.prop("compatible", b"riscv,cpu-intc\0")
    b.prop("phandle", cells(1))
    b.end()
    b.end()
    b.end()
    b.begin("memory@80000000")
    b.prop("device_type", b"memory\0")
    b.prop("reg", cells(0x80000000, 0x7FF000))
    b.end()
    b.begin("soc")
    b.prop("#address-cells", cells(1))
    b.prop("#size-cells", cells(1))
    b.prop("compatible", b"simple-bus\0")
    b.prop("ranges", b"")
    b.begin("interrupt-controller@c000000")
    b.prop("compatible", b"sifive,plic-1.0.0\0riscv,plic0\0")
    b.prop("reg", cells(0x0C000000, 0x400000))
    b.prop("#address-cells", cells(0))
    b.prop("#interrupt-cells", cells(1))
    b.prop("interrupt-controller", b"")
    b.prop("interrupts-extended", cells(1, 11, 1, 9))
    b.prop("riscv,ndev", cells(1))
    b.prop("phandle", cells(2))
    b.end()
    b.begin("serial@10000000")
    b.prop("compatible", b"ns16550a\0")
    b.prop("reg", cells(0x10000000, 0x100))
    b.prop("interrupt-parent", cells(2))
    b.prop("interrupts", cells(uart_source))
    b.end()
    if overflow is not None:
        b.begin("stack-overflow")
        b.prop("compatible", b"takibi-test,stack-overflow\0")
        b.prop("reg", cells(overflow, 1))
        b.end()
    b.end()
    b.end()
    return b.finish([])


def write_dtb(out, name, uart_source, overflow=None):
    path = os.path.join(out, name)
    with open(path, "wb") as f:
        f.write(soc_dtb(uart_source, overflow))
    return path


# harness.ICOUNT only for the programs that no key drives (boot_lines): their
# sleeps are then instruction budgets, whatever the host's load. A boot that
# waits for a key runs on the host's clock, or sleep=off would make a second
# between two keys thousands of ticks.
# qemu-tick-window: host-ceiling one hart; the verdict is the printed lines,
# and a count of idle passes with room for three seconds of ticks.
def device_memory(path, elf):
    """The stand-in's registers and pixels, written out by QEMU, over its QMP
    socket at path, and what lay past the picture before the boot. The guest is
    stopped meanwhile."""
    past = harness.symbol_address(elf, "fb_standin_pixels") - harness.RAM_BASE
    rest = harness.used_bytes()[past + FB_BYTES:past + FB_WINDOW]
    out = path + ".memory"
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as qmp:
        qmp.settimeout(QMP_TIMEOUT)
        qmp.connect(path)
        stream = qmp.makefile("rw")
        stream.readline()  # the greeting

        def ask(command, **arguments):
            stream.write(json.dumps({"execute": command,
                                     "arguments": arguments}) + "\n")
            stream.flush()
            while True:
                answer = json.loads(stream.readline())
                if "error" in answer:
                    raise SystemExit("FAIL %s: QEMU refused %s: %s"
                                     % (LANE, command, answer["error"]))
                if "return" in answer:
                    return

        def memory(symbol, size):
            ask("pmemsave", val=harness.symbol_address(elf, symbol), size=size,
                filename=out)
            with open(out, "rb") as f:
                return f.read()
        ask("qmp_capabilities")
        ask("stop")
        seen = (memory("fb_standin_registers", FB_REGISTERS),
                memory("fb_standin_pixels", FB_WINDOW), rest)
        ask("cont")
        return seen


# Programs that must be refused before they run: name, what, which bytes.
PROGRAM_PLANTS = [
    ("low", "a program below the user window",
     lambda programs: programs[LOW_BASE]),
    ("wrapping", "a program whose size wraps 2^32",
     lambda programs: wrapping_program(programs[PROGRAM_BASE])),
]


def boot(rom, elf, dtb, end=END):
    """The transcript up to end, or until the kernel is silent too long, and
    the framebuffer as device_memory gives it, None before end.
    dtb: the blob in the flash window, or None for an erased one."""
    def ready(text, sent):
        return WAITS[sent] in text
    text, seconds, screens = session(rom, elf, dtb, ready, KEYS, KEY_AFTER, end)
    return text, seconds, screens[-1] if end in text else None


def boot_slides(rom, elf, dtb):
    """The viewer's transcript, and the framebuffer at each of its prompts:
    the keys of SLIDES_TYPED, each string sent at the next prompt. It ends at
    the prompt after the last, or when the viewer does."""
    def ready(text, sent):
        return text.count(b"> \n") > sent
    keys = [typed.encode() for typed, _ in harness.SLIDES_TYPED] + [b""]
    text, _, screens = session(rom, elf, dtb, ready, keys, 0.0, VIEWER_END, True)
    return text, screens


def boot_lines(rom, elf, dtb, end=VIEWER_END):
    """(transcript, seconds) of a program in OTHERS, up to the line end."""
    text, seconds, _ = session(rom, elf, dtb, None, (), 0.0, end,
                               clock=harness.ICOUNT)
    return text, seconds


def lines_fault(text, lines, end):
    """What is wrong with a run of a program in OTHERS, or None. lines: one for each part; end: the program's end."""
    for line in (MODE, *lines, end):
        if line not in text:
            return "no %r" % line
    return "a FAIL line" if FAIL in text else None


def family_fault(text):
    return lines_fault(text, FAMILY_LINES, VIEWER_END + b"60")


def files_fault(text):
    return lines_fault(text, FILES_LINES, VIEWER_END + b"61")


def exec_fault(text):
    return lines_fault(text, EXEC_LINES, VIEWER_END + b"62")


def calls_fault(text):
    return lines_fault(text, CALLS_LINES, POWER_OFF)


def production_fault(text):
    return lines_fault(text, PRODUCTION_LINES, VIEWER_END + b"62")


# What each control of a line-judged boot needs: judge and plant.
def line_controls():
    return [(judge, plant) for _, plants, judge in OTHERS for plant in plants] + [
        (production_fault, plant) for plant in PRODUCTION_PLANTS]


# Programs that take the viewer's place: name, plants, judge.
OTHERS = [("family", FAMILY_PLANTS, family_fault), ("files", FILES_PLANTS, files_fault),
          ("exec", EXEC_PLANTS, exec_fault), ("calls", CALLS_PLANTS, calls_fault)]
# Plants in a file that is only assembled: (name, the core it links, files).
ASM_PLANTS = [("no-preempt-word", "kernel", {ENTRY: (PREEMPT_CLEAR, "")}),
              ("kept-tp", "slides", {KERNEL_TRAP: (SPLIT, KEPT_TP)})]
DEAF = {SOC_RUN: ("    irq_uart_rx_unmask();\n", "")}


def boot_overflow(rom, elf, dtb, end):
    """The transcript of a boot whose DTB asks for a stack overflow, up to
    end."""
    text, _, _ = session(rom, elf, dtb, None, (), 0.0, end)
    return text


def overflow_fault(text, name):
    """What is wrong with a report of a stack overflow, or None. name: the
    stack's in the report."""
    for line in (MODE, READY, HELD, OVERFLOW_FROM, OVERFLOW_REPORT, name):
        if line not in text:
            return "no %r" % line
    if FAIL in text or text.count(OVERFLOW_REPORT) != 1:
        return "a FAIL line or a second report"
    if text.index(HELD) > text.index(OVERFLOW_FROM):
        return HELD_LATE
    # The guard page is the run's lowest: the sp that trapped lies in it.
    sp = int(text.split(OVERFLOW_FROM)[1].split()[0], 16)
    return None if sp % 0x8000 < 0x1000 else "sp %#x is in no guard page" % sp


def has_come(end, text):
    """Whether end is in text. VIEWER_END: with the whole number after it, or a
    power-off."""
    if end == VIEWER_END and POWER_OFF in text:
        return True
    return re.search(re.escape(end) + (rb"\d+\D" if end == VIEWER_END else b""),
                     text) is not None


def session(rom, elf, dtb, ready, keys, after, end, every=False, clock=()):
    """(transcript without returns, seconds, screens). keys[k] is sent once
    ready(transcript, k) has held for `after` seconds; the framebuffer is read
    then when `every` is set, and at end."""
    with tempfile.TemporaryDirectory(prefix="riscv32-core-") as own:
        qmp = os.path.join(own, "qmp")
        loader = [] if dtb is None else [
            "-device", "loader,file=%s,addr=%#x,force-raw=on"
            % (dtb, SOC_DTB_ADDRESS)]
        process = subprocess.Popen(
            [harness.QEMU, "-machine", harness.MACHINE, "-cpu", harness.CPU,
             "-m", "8M", "-smp", "1", *clock]
            + loader + ["-bios", rom] + harness.used_ram(elf)
            + qemu_alignment.arguments(elf) + ["-nographic", "-monitor", "none", "-qmp", "unix:%s,server=on,wait=off" % qmp,
                        "-serial", "stdio"],
            env=dict(os.environ, TAKIBI_QEMU_ARCH="riscv32"),
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        text, start, sent, waits_since = b"", time.monotonic(), 0, None
        limit = start + TIMEOUT
        screens = []
        try:
            while (not has_come(end, text) and time.monotonic() < limit
                   and not (every and sent == len(keys))):
                some, _, _ = select.select([process.stdout], [], [], 0.1)
                if some:
                    piece = os.read(process.stdout.fileno(), 4096)
                    if not piece:
                        break
                    text = (text + piece).replace(b"\r", b"")
                if sent < len(keys) and ready(text, sent):
                    now = time.monotonic()
                    waits_since = waits_since or now
                    if now - waits_since >= after:
                        if every:
                            screens.append(device_memory(qmp, elf))
                        process.stdin.write(keys[sent])
                        process.stdin.flush()
                        sent, waits_since = sent + 1, None
                        limit = time.monotonic() + KEY_ANSWER
            # After a misaligned access no QEMU is left to ask.
            if (has_come(end, text) and not every
                    and qemu_alignment.REFUSED not in text):
                screens.append(device_memory(qmp, elf))
        finally:
            process.kill()
            process.wait()
    return text, time.monotonic() - start, screens


def slides_fault(text, screens):
    """What is wrong with a run of the viewer on the test slides, or None: each
    screen must be its slide's in the slide file, to the pixel, and then the
    lines must be the file's."""
    deck = slides.test_deck()
    numbers = [1] + [number for _, number in harness.SLIDES_TYPED]
    for draw, (number, screen) in enumerate(zip(numbers, screens), 1):
        palette, pixels = deck.slides[number - 1]
        fault = fb_fault(*screen, picture=(pixels, palette))
        if fault:
            return "slide %d, draw %d: %s" % (number, draw, fault)
    if len(screens) != len(numbers):
        return "%d screens, not %d" % (len(screens), len(numbers))
    if FAIL in text or MODE not in text or not text.replace(KERNEL_WAITS, b"").endswith(
            slides_lines(deck) + b"> \n"):
        return "wrong lines"
    return None


def wrong_decks():
    """name, what, slide file, and how the lane must refuse it: the start of
    slides_fault's answer, or the viewer's own line."""
    good = slides.test_deck()
    one, two, three = good.slides
    # The first pixel of line 1, which slides.shown_sum does not cover.
    pixels = bytearray(two[1])
    pixels[good.shape.stride] ^= 1
    small = slides.Shape(320, 240, 4)
    return [
        ("one-pixel", "a slide with one wrong pixel",
         slides.pack_deck(slides.Deck(good.shape, [
             one, (two[0], bytes(pixels)), three])),
         "slide 2, draw 2: a wrong pixel: the first of 1 bytes is that of (0, 1)"),
        ("exchanged", "two slides exchanged",
         slides.pack_deck(slides.Deck(good.shape, [one, three, two])),
         "slide 2, draw 2: a wrong "),
        ("magic", "a slide file with a wrong magic number",
         b"X" + slides.pack_deck(good)[1:], b"slides: wrong magic\n"),
        ("shape", "slides of another shape",
         slides.pack_deck(slides.Deck(small, [slides.slide(
             [[0] * small.width] * small.height, "small", shape=small)])),
         b"slides: the framebuffer has another shape\n"),
    ]


def build_images(takibi, out, controls):
    """{name: path} of what main boots: with controls, the plants' too."""
    if controls:
        plants_fit()
    images = {"rom": harness.build_rom(os.path.join(out, "rom"))}
    programs = program_build(takibi, os.path.join(out, "program"))
    images["kernel"] = build(takibi, os.path.join(out, "kernel"))
    images["slides"] = build(takibi, os.path.join(out, "slides"),
                             main=SLIDES_QEMU_MAIN)
    # Another program in the viewer's place: one more boot and no more compile.
    for name, _, _ in OTHERS:
        images[name] = other_program_image(
            images["slides"], name, programs["viewer"], programs[name])
    images["production"] = build(takibi, os.path.join(out, "production"),
                                 main=PRODUCTION_MAIN)
    images["soc.dtb"] = write_dtb(out, "soc.dtb", 1)
    images["source10.dtb"] = write_dtb(out, "source10.dtb", 10)
    for which, _, _ in OVERFLOWS:
        name = "overflow%d.dtb" % which
        images[name] = write_dtb(out, name, 1, which)
    if not controls:
        images["moving"] = other_program_image(
            images["kernel"], "moving", programs[PROGRAM_BASE], programs[None])
        return images
    for name, _, other, _ in wrong_decks():
        # Padded, so that the file system has the same length.
        images[name] = other_program_image(
            images["slides"], name, programs["root"],
            slides_root(out, other.ljust(len(slides.pack_deck(slides.test_deck())), b"\0"),
                        programs))
    program = programs[PROGRAM_BASE]
    for name, _, other in PROGRAM_PLANTS:
        images[name] = other_program_image(
            images["kernel"], name, program, other(programs))
    for name, _, needle, plant, _, _ in PLANTS:
        images[name] = build(takibi, os.path.join(out, name),
                             planted_texts({MAIN: (needle, plant)})[MAIN])
    for name, files in core_plants():
        texts = planted_texts(files)
        with tempfile.TemporaryDirectory(prefix="riscv32-core-") as tmp:
            images[name] = build(takibi, os.path.join(out, name),
                                 cwd=planted_tree(tmp, texts))
    for other, name, files in [(other, plant[0], plant[2]) for other, plants, _
                               in OTHERS for plant in plants]:
        with tempfile.TemporaryDirectory(prefix="riscv32-core-") as tmp:
            texts = planted_texts(files)
            planted = build(takibi, os.path.join(out, name), main=SLIDES_QEMU_MAIN,
                            cwd=planted_tree(tmp, texts), asm=texts)
        images[name] = other_program_image(
            planted, other, programs["viewer"], programs[other])
    for name, _, files, _ in PRODUCTION_PLANTS:
        with tempfile.TemporaryDirectory(prefix="riscv32-core-") as tmp:
            images[name] = build(takibi, os.path.join(out, name), main=PRODUCTION_MAIN,
                                 cwd=planted_tree(tmp, planted_texts(files)))
    for name, core, files in ASM_PLANTS:
        images[name] = build(takibi, os.path.join(out, name),
                             obj=os.path.join(out, core, "core.o"),
                             asm=planted_texts(files))
    images["kept-tp"] = other_program_image(
        images["kept-tp"], "family", programs["viewer"], programs["family"])
    return images


def main(argv):
    controls = "--controls" in argv[1:]
    args = [a for a in argv[1:] if a not in ("--controls", "--soc", "--compile-only")]
    if len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    takibi, out = os.path.abspath(args[0]), os.path.abspath(args[1])
    if "--compile-only" in argv[1:]:
        return compile_only(takibi, out)
    if os.environ.get("TAKIBI_SLIDES"):
        raise SystemExit("FAIL %s: runs on the test slides; unset "
                         "TAKIBI_SLIDES" % LANE)
    if "--soc" in argv[1:]:
        return main_soc(takibi, out, controls)
    # Every image first: the vCPU lease is for the boots alone (#2486).
    images = build_then_lease(lambda: build_images(takibi, out, controls),
                              os.path.join(out, "images.json"), 1)
    rom, kernel = images["rom"], images["kernel"]
    good, wrong = images["soc.dtb"], images["source10.dtb"]
    text, seconds, screen = boot(rom, kernel, good)
    sys.stdout.write(text.decode(errors="replace"))
    if FAIL in text or not all(
            line in text.replace(b"\r", b"")
            for line in (MODE, READY, PASS_DTB, PASS, PASS_LOG, HELD, PASS_KEY, PROGRAM_UP, FB_LINE_SEEN)
            + PROGRAM_KEYS + (END,)):
        print("FAIL %s: a required line is missing or a FAIL line is there" % LANE,
              file=sys.stderr)
        return 1
    fb_image(os.path.join(out, "fb0.ppm"), *screen)
    fault = fb_fault(*screen)
    if fault:
        print("FAIL %s: the framebuffer holds %s" % (LANE, fault), file=sys.stderr)
        return 1
    text, screens = boot_slides(rom, images["slides"], good)
    for draw, screen in enumerate(screens, 1):
        fb_image(os.path.join(out, "slides-draw%d.ppm" % draw), *screen)
    fault = slides_fault(text, screens)
    if fault:
        sys.stdout.write(text.decode(errors="replace"))
        print("FAIL %s: the slide viewer: %s" % (LANE, fault), file=sys.stderr)
        return 1
    other_seconds = []
    for name, _, judge in OTHERS:
        text, seconds_of_one = boot_lines(rom, images[name], good)
        other_seconds.append(seconds_of_one)
        fault = judge(text)
        if fault:
            sys.stdout.write(text.decode(errors="replace"))
            print("FAIL %s: program/%s.tkb: %s" % (LANE, name, fault), file=sys.stderr)
            return 1
    text, production_seconds = boot_lines(rom, images["production"], good)
    fault = production_fault(text)
    if fault:
        sys.stdout.write(text.decode(errors="replace"))
        print("FAIL %s: the neutral production boot: %s" % (LANE, fault), file=sys.stderr)
        return 1
    for which, what, name in OVERFLOWS:
        text = boot_overflow(rom, kernel, images["overflow%d.dtb" % which], name)
        fault = overflow_fault(text, name)
        if fault:
            sys.stdout.write(text.decode(errors="replace"))
            print("FAIL %s: the overflow of %s: %s" % (LANE, what, fault),
                  file=sys.stderr)
            return 1
    if not controls:
        text, _, _ = boot(rom, images["moving"], good, MOVING_LINES[-1])
        if FAIL in text or not all(
                line in text.replace(b"\r", b"") for line in MOVING_LINES):
            print("FAIL %s: the position-independent program did not run: %r"
                  % (LANE, text[-1500:]), file=sys.stderr)
            return 1
        report_pass(LANE, "the riscv32 core booted, ran out of pages and of "
                    "stack slots, got every stack back, slept, was "
                    "woken by two keys and gave them to a program in U, whose "
                    "picture is in the framebuffer to the pixel, in "
                    "%.2fs; the slide viewer in U showed %d slides on keys, "
                    "each to the pixel; a program forked and waited in %.2fs; "
                    "one read files from an ext2 image in memory in %.2fs and one ran others from there in %.2fs; "
                    "one had Linux's answers from more system calls in %.2fs; "
                    "the neutral production boot started PID 1 from that image in %.2fs; "
                    "one of the other ELF type ran too; "
                    "%d stack overflows were reported from their guard pages"
                    % (seconds, len(screens), *other_seconds,
                       production_seconds,
                       len(OVERFLOWS)),
                    boots=8 + len(OVERFLOWS))
        return 0
    for name, what, _, _, reason, broken in PLANTS:
        text, _, _ = boot(rom, images[name], good)
        # Every plant but the first two boots as far as the wait for a key.
        reached = READY if broken == PASS else PROGRAM_UP.strip()
        if (reached not in text or broken in text.replace(b"\r", b"")
                or (reason is not None and FAIL + reason not in text)):
            print("FAIL %s-controls: %s was not refused: %r"
                  % (LANE, what, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused" % what)
    for what, dtb, seen in (
            ("a DTB whose UART is on source 10", wrong, b"10 context 1 harts 1"),
            ("an erased flash", None, b"0 context 0 harts 0")):
        text, _, _ = boot(rom, kernel, dtb)
        if FAIL + MISREAD + seen not in text or PASS_DTB in text:
            print("FAIL %s-controls: %s was not refused: %r"
                  % (LANE, what, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused" % what)
    for name, what, _, line, fault in FB_PLANTS:
        text, _, screen = boot(rom, images[name], good)
        seen = None if screen is None else fb_fault(*screen)
        if (line not in text.replace(b"\r", b"") or (seen is None) != (fault is None)
                or (fault is None and END in text)
                or (fault is not None and not seen.startswith(fault))):
            print("FAIL %s-controls: %s was not refused (%s): %r"
                  % (LANE, what, seen, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused%s" % (what, ": " + seen if seen else ""))
    for name, what, _, refusal in wrong_decks():
        text, screens = boot_slides(rom, images[name], good)
        fault = slides_fault(text, screens)
        # The viewer cannot see a pixel that its sum does not cover.
        if (refusal not in text or b" draw " in text if isinstance(refusal, bytes)
                else not (fault or "").startswith(refusal)):
            print("FAIL %s-controls: %s was not refused (%s): %r"
                  % (LANE, what, fault, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused: %s" % (what, fault))
    for judge, (name, what, _, line) in line_controls():
        text, _ = boot_lines(rom, images[name], good, line or VIEWER_END)
        fault = judge(text)
        if MODE not in text or fault is None or (line or VIEWER_END) not in text:
            print("FAIL %s-controls: %s was not refused (%s): %r"
                  % (LANE, what, fault, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused: %s" % (what, fault))
    # Without its guard a stack writes into the run below it and goes on; a
    # trap entry that does not look at sp cannot report from a guard page.
    for name, what, line in (
            ("no-guard", "a static stack without its guard page",
             FAIL + WROTE_THROUGH),
            ("no-stack-test", "a trap entry without the stack test", NOT_NAMED)):
        text = boot_overflow(rom, images[name], images["overflow1.dtb"], line)
        if line not in text or OVERFLOW_REPORT in text:
            print("FAIL %s-controls: %s was not refused: %r"
                  % (LANE, what, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused" % what)
    # GitHub issue #2581.
    text, _, _ = boot(rom, images["no-log-queue"], good)
    held = boot_overflow(rom, images["held-output"], images["overflow1.dtb"],
                         OVERFLOWS[0][2])
    fault = overflow_fault(held, OVERFLOWS[0][2])
    for (_, what, _), refused, text in (
            (LOG_PLANTS[0], FAIL + LOG_WAITED in text.replace(b"\r", b"") and PASS_LOG not in text, text),
            (LOG_PLANTS[1], OVERFLOW_FROM in held and fault == HELD_LATE, held)):
        if not refused:
            print("FAIL %s-controls: %s was not refused: %r"
                  % (LANE, what, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused" % what)
    # GitHub issue #2063: the kernel takes the program's tp for its hart id.
    text, _ = boot_lines(rom, images["kept-tp"], good, PREEMPT_STOP)
    if WRONG_HART not in text or PREEMPT_STOP not in text:
        print("FAIL %s-controls: a kernel that keeps the tp of a program without "
              "a stack was not refused: %r" % (LANE, text[-1500:]), file=sys.stderr)
        return 1
    print("control: a kernel that keeps the tp of a program without a stack: refused")
    # GitHub issue #2514: passes when RAM starts as 0, as the board's does not.
    text = boot_overflow(rom, images["no-preempt-word"], good, PREEMPT_STOP)
    if MODE not in text or PREEMPT_STOP not in text or PASS_KEY in text:
        print("FAIL %s-controls: static stacks whose preempt word is not zeroed "
              "were not refused: %r" % (LANE, text[-1500:]), file=sys.stderr)
        return 1
    print("control: static stacks whose preempt word is not zeroed: refused")
    for name, what, _ in PROGRAM_PLANTS:
        text, _, _ = boot(rom, images[name], good)
        if FAIL + NOT_STARTED not in text or PROGRAM_UP.strip() in text:
            print("FAIL %s-controls: %s was not refused: %r"
                  % (LANE, what, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused" % what)
    report_pass(LANE + "-controls", "%d planted faults are refused"
                % (len(PLANTS) + len(FB_PLANTS) + len(PROGRAM_PLANTS)
                   + len(line_controls()) + len(wrong_decks()) + len(LOG_PLANTS) + 6),
                boots=13 + len(line_controls()) + len(OVERFLOWS) + len(PLANTS) + len(FB_PLANTS) + len(PROGRAM_PLANTS)
                + len(wrong_decks()) + len(LOG_PLANTS))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
