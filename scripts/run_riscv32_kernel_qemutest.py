#!/usr/bin/env python3
"""The riscv32 kernel-shaped harness on QEMU virt (GitHub issue #1671, #50).

run_riscv32_kernel_qemutest.py [--compile-only | --controls] [--platform soc|soc-fb|soc-slides] <takibi> <build-dir>
    --compile-only runs only the takibi step of the platform's (or QEMU
    virt's) kernel: langcheck's compile of every riscv32 root (#1972, #1973).
    With --platform (GitHub issue #1628), the same harness on the
    takibi-hardware SoC's simulation instead: see SOC_PLATFORMS below.
    Assemble the boot ROM (for now the TEMPORARY stand-in
    kernel/tests/riscv32_kernel/rom/, until takibi-hardware#37's ROM is
    pinned), compile kernel/tests/riscv32_kernel/boot.tkb for riscv32 with
    kernel/arch/riscv/boot/entry.S and link_qemu.ld, and boot both on
    QEMU virt as maintainer decision D58 sets it up: -machine
    virt,aclint=on, -cpu rv32,sstc=on,zicbom=true,cbom_blocksize=32 (#1867), -m 8M, -smp 4, the ROM through
    -bios, and -icount shift=0,sleep=off so guest time counts
    instructions, not host time (#1870). The
    ROM mrets to the kernel in S-mode; entry.S checks S-mode before main and
    points stvec at the compiler-generated riscv_trap_entry
    (kernel/arch/riscv/kernel/trap.tkb). main reads the timer rate from the
    DTB, takes one breakpoint, one illegal instruction (probes.S) and one
    Sstc timer interrupt through it, releases harts 1-3 and passes one
    ACLINT SSWI IPI around the ring 0 -> 1 -> 2 -> 3 -> 0 (#1671 slice d),
    lets every hart take three ticks from its own Sstc timer (#1675),
    takes one timer interrupt inside el1_preempt_spin's loop, whose
    registers must survive it (el1_preempt_spin.S, #1841 slice 19),
    cleans a DMA buffer once through Zicbom cbo.clean (#1867: execution
    only, QEMU has no cache model),
    turns Sv32 on through kernel/arch/riscv/mm/mmu.tkb and checks the
    kernel identity's permissions (#1841), and enters a user
    program in U-mode that writes one line and exits through ecall.
    Requires exactly the boot line, the traps PASS line, the ring PASS
    line, the timers PASS line, the spin, dma, plic, mmu and contexts PASS lines, the user's line and the user PASS line, and a clean finisher exit
    within the timeout. Four vCPUs through scripts/qemu.sh under the
    host-wide lease (#719). A run that times out is refused with every
    hart's pc, sstatus, sie, sip and stimecmp and the ring and tick
    globals, read through QEMU's gdbstub before the guest is killed
    (#1880).

    A misaligned access ends the run (qemu_alignment.py, #2531). QEMU
    10.2 with that plugin's memory callbacks returns from wfi before
    anything rang, which the architecture allows, and the events line then
    passes without a sleeping hart. So the passing kernel boots a second
    time without the plugin, and so does the plant that rings no sleeping
    hart (#2910).

--controls first runs the passing case, then must refuse within its bound:
a wrong expected line, a kernel start that never reaches main (hung; its refusal must carry
all four harts' registers with hart 0's pc at _start, #1880), and
a probes.S that breaks twice (main must print
its FAIL line, which is refused). Three runs must instead show a specific
transcript: the double breakpoint prints the FAIL line and stops cleanly;
a kernel whose first instruction is an S-mode ecall (never delegated)
reaches the ROM's M-mode stop, which prints exactly "!M00000009" and
parks until the timeout; and a ROM that jumps to the kernel without
leaving M-mode leaves it parked by entry.S's S-mode check, with no output.
The Zicbom probe (#1867) has no negative control: QEMU 8.2.2 executes the
CBOs without a trap even with zicbom=false or with menvcfg.CBIE/CBCFE
clear (measured 2026-12-19), so neither plant is refused here. The FPGA's
intentional-omission test (takibi-hardware#65) carries the negative side.
Two planted boot.tkb copies prove Sv32 enforcement: a user program whose
write ecall is replaced by a load from address 0 (a kernel-only mapping)
must print the load page fault line, and a user page mapped without U must
print the instruction page fault line; both stop cleanly. The kernel
also checks stval (0 for the load, the user page's base for the fetch):
a load from address 4 instead must print the unexpected-stval line, and
is refused against the load page fault transcript. The ring has
three controls that must print their FAIL line and stop cleanly: a boot.tkb
whose released harts do not pass the IPI on (hart 0 waits 100 ms), QEMU
with aclint=off (no SSWI node in the DTB), and -smp 2 (not four harts).
A boot.tkb whose released harts never arm their own timer must print the
timers FAIL line (hart 0 waits 100 of its own ticks).
The breakpoint probe holds a known s0 (#1892); a frame_pointer.tkb planted
to read x9 instead of s0 must print the frames FAIL line and stop cleanly.
The same frame's sepc and sstatus are checked against the ebreak's address
and the sstatus bits the probe sets (#1894); a frame_resume.tkb planted to
read a wrong word (sstatus for sepc, the pinned s0 for sstatus) must print the
matching frames FAIL line and stop cleanly.

An S-mode store to the kernel text and a fetch from kernel data must print
the exception evidence and park; a writable and executable kernel megapage
and a wrong ASID in satp must print their mmu FAIL lines (#1841 slice 15),
and so must a satp write under ASID 0 with no flush (#1841 slice 18).
An el1_preempt_spin.S planted to change one register in its loop, one whose
begin address is its end, and a boot.tkb that never arms the timer for the
spin must print the three spin FAIL lines (#1841 slice 19).
A user_entry.S planted to lose one register, to resume a close slot on the
resumer's stack or to reach the idle stack with interrupts open, and a
context_check.tkb without its after_switch hook must print the contexts FAIL
lines (#1841 slice 25).

Every kernel image this script links with the real entry.S (the passing
one and the planted probes.S and boot.tkb copies) first passes
scripts/buildcheck_riscv32_asm_invariants.py (#1676): the sret return
interval and assembly's declared entries, checked on the disassembled
image. --controls also runs that check's own planted shapes.
"""
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time

import qemu_alignment
import slides
from pass_line import report_pass
from qemu_vcpu_lease import QEMU, build_then_lease

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HARNESS = os.path.join(ROOT, "kernel", "tests", "riscv32_kernel")
ARCH_BOOT = os.path.join(ROOT, "kernel", "arch", "riscv", "boot")
ROM_SRC = os.path.join(HARNESS, "rom", "qemu_virt_rom.S")
ROM_LD = os.path.join(HARNESS, "rom", "rom.ld")
MAIN = os.path.join(HARNESS, "boot.tkb")
PROBES = os.path.join(HARNESS, "probes.S")
# The kernel's caller frame and stack (#1890), which boot.tkb's frame check
# calls as the irqsoff walk does.
CALLER_FRAME = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel",
                            "caller_frame.S")
TRAP_SPLIT = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel",
                          "kernel_trap.S")
# The spin a preemption interrupts (#1841 slice 19). QEMU virt's kernel only:
# the SoC harness roots do not call it.
SPIN = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel",
                    "el1_preempt_spin.S")
# The kernel contexts' departures and resumes (#1841 slice 25), and the
# callers with known registers context_check.tkb runs them from. QEMU virt's
# kernel only, as the spin.
USER_ENTRY = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel",
                          "user_entry.S")
CONTEXT_PROBE = os.path.join(HARNESS, "context_probe.S")
# The Takibi symbols assembly may name (#1133, #1676): entry.S calls main
# (hart 0) and secondary_main (harts 1-3) and points stvec at the
# generated trap entry.
TRAP_ENTRY = "riscv_trap_entry"
# The two roots that kernel_trap.S parts the entry's traps to (#2563).
TRAP_ROOTS = ["riscv_trap_exception", "riscv_trap_interrupt"]
ASM_ENTRIES = " ".join(["main", "secondary_main", TRAP_ENTRY] + TRAP_ROOTS)
# user_entry.S enters the idle loop and the stop report.
USER_ENTRY_ENTRIES = (" kernel_idle_exit_reenter kernel_idle_yield_reenter "
                      "kernel_idle_block_reenter kernel_idle_tick_reenter "
                      "kernel_idle_boot_reenter kernel_invariant_evidence")
# GitHub issue #1881: the only symbols that may hold a wfi -- entry.S's two
# parks (SIE clear since reset) and the #1875 helpers in timer.tkb.
WFI_SYMBOLS = ("secondary park riscv_park_wait riscv_wait_then_take_interrupt "
               "arch_event_wait")
TRIPLE = "riscv32-unknown-none-elf"
BOOT = b"takibi riscv32 kernel: S-mode entry\n"
EXPECTED = (BOOT + b"PASS riscv32 traps: breakpoint illegal-instruction timer\n"
            + b"PASS riscv32 ipi: ring 0 1 2 3 0\n"
            + b"PASS riscv32 timers: every hart ticked on its own timer\n"
            + b"PASS riscv32 stops: debug while masked, quiescent at the "
            + b"unmask\n"
            + b"PASS riscv32 events: before, asleep, with a stop, after an "
            + b"interrupt\n"
            + b"PASS riscv32 spin: registers survived a tick inside the loop\n"
            + b"PASS riscv32 dma: zicbom clean\n"
            + b"PASS riscv32 plic: claim uart complete\n"
            + b"PASS riscv32 mmu: kernel identity W^X, satp names the root, "
            + b"ASID 0 flushes\n"
            + b"PASS riscv32 stacks: 129 slots, two mapped, guard empty, "
            + b"all given back\n"
            + b"PASS riscv32 memory: the DTB names 8 MiB at 0x80000000\n"
            + b"PASS riscv32 contexts: idle, swap, close slot, hooked frame\n"
            + b"user: hello from U-mode\n" + b"PASS riscv32 user: write exit\n")
TRAPS_PASS = BOOT + b"PASS riscv32 traps: breakpoint illegal-instruction timer\n"
TRAPS_FAIL = BOOT + b"FAIL riscv32 traps: a trap was not seen exactly once\n"
# GitHub issue #1892: frame_pointer.tkb planted to read x9 instead of s0
# (x8); the breakpoint's trapped s0 check must print its FAIL line.
FRAME_POINTER = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel",
                             "frame_pointer.tkb")
FRAME_POINTER_USE = 'use "kernel/arch/@/kernel/frame_pointer.tkb";\n'
FRAME_POINTER_S0 = "frame_general(frame, 8)"
FRAME_POINTER_X9 = "frame_general(frame, 9)"
TRAP_S0_FAIL = BOOT + (b"FAIL riscv32 frames: frame_interrupted_frame_pointer"
                       b" is not the trapped s0\n")
# GitHub issue #1894: frame_resume.tkb planted to read a wrong frame word.
FRAME_RESUME = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel",
                            "frame_resume.tkb")
FRAME_RESUME_USE = 'use "kernel/arch/@/kernel/frame_resume.tkb";\n'
FRAME_RESUME_SEPC = "return frame_sepc(frame);"
FRAME_RESUME_SEPC_NEXT = "return frame_sstatus(frame);"
FRAME_RESUME_SSTATUS = "return frame_sstatus(frame);"
# frame_word is private to frame_ref.tkb, so the sstatus plant reads the
# x8 word: the probe pins s0 to 0x5eed5000, whose SPP/SPIE/SUM bits are SUM
# alone, never the SPP | SUM the check wants.
FRAME_RESUME_SSTATUS_WRONG = "return frame_general(frame, 8);"
TRAP_RETURN_ADDRESS_FAIL = BOOT + (b"FAIL riscv32 frames: frame_return_address"
                                   b" is not the ebreak\n")
TRAP_SAVED_STATE_FAIL = BOOT + (b"FAIL riscv32 frames: frame_saved_state"
                                b" is not the trapped sstatus\n")
# GitHub issue #2065: the breakpoint hook planted to open the user-access
# window, as a trap entry that leaves SUM alone would hand it over.
WINDOW_READ = "    atomic_word_store(&breakpoint_live_state, csrr_sstatus());\n"
WINDOW_OPEN = "    unsafe { csrw_sstatus(csrr_sstatus() | PROBE_WINDOW_OPEN); }\n" + WINDOW_READ
TRAP_WINDOW_FAIL = BOOT + (b"FAIL riscv32 frames: a trap left the user-access"
                           b" window open\n")
RING_PASS = TRAPS_PASS + b"PASS riscv32 ipi: ring 0 1 2 3 0\n"
TIMERS_PASS = RING_PASS + b"PASS riscv32 timers: every hart ticked on its own timer\n"
TIMERS_FAIL = RING_PASS + b"FAIL riscv32 timers: a hart did not tick on its own timer\n"
# GitHub issue #1841 slice 21: stop requests to a hart whose ordinary IRQs are
# masked (kernel/arch/riscv/kernel/ipi_reason.tkb).
STOPS_PASS = TIMERS_PASS + (b"PASS riscv32 stops: debug while masked, "
                            b"quiescent at the unmask\n")
STOPS_MASKED = TIMERS_PASS + (b"FAIL riscv32 stops: a quiescent stop was "
                              b"served while masked\n")
STOPS_DEBUG = TIMERS_PASS + (b"FAIL riscv32 stops: a debug stop was not "
                             b"served while masked\n")
STOPS_UNMASK = TIMERS_PASS + (b"FAIL riscv32 stops: the deferred stop was not "
                              b"served at the unmask\n")
# Plants: boot.tkb opens the enables without irq_ordinary_unmask's look at
# the deferred reasons (trap.tkb uses irq_ordinary.tkb, so not a copy of it);
# trap.tkb takes a quiescent stop as if nothing were masked; trap.tkb clears
# SSIP after it has served what it read, which erases the ring of the request
# that arrived during the handler.
STOPS_UNMASK_CALL = "    irq_ordinary_unmask();\n"
STOPS_UNMASK_BARE = "    csrw_sie(csrr_sie() | RISCV_SIE_ORDINARY);\n"
TRAP = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel", "trap.tkb")
TRAP_USE = 'use "kernel/arch/@/kernel/trap.tkb";\n'
TRAP_MASKED = "irq_ordinary_masked());"
TRAP_ACK = "        riscv_ipi_acknowledge();\n"
TRAP_SERVE = ("        if (reasons != 0) { "
              "riscv_trap_stop_requested(reasons); }\n")
# GitHub issue #85: arch_event_wait and arch_event_notify
# (kernel/arch/riscv/kernel/event_wait.tkb). QEMU runs every store in order,
# so the fences are the model's to check (kernel/models/EventWait.tla).
EVENT_PASS = STOPS_PASS + (b"PASS riscv32 events: before, asleep, with a "
                           b"stop, after an interrupt\n")
EVENT_FAIL = STOPS_PASS + b"FAIL riscv32 events: "
EVENT_BEFORE = EVENT_FAIL + b"a notify before the wait was lost\n"
EVENT_ASLEEP = EVENT_FAIL + b"a notify did not wake a sleeping hart\n"
EVENT_STOP = EVENT_FAIL + b"a stop on a notify's SSWI was not served once\n"
EVENT_TRAP = EVENT_FAIL + b"an interrupt before the wait was lost\n"
EVENT_SIE = EVENT_FAIL + b"the wait changed sstatus.SIE\n"
EVENT_WAIT = os.path.join(ROOT, "kernel", "arch", "riscv", "kernel",
                          "event_wait.tkb")
EVENT_USE = 'use "kernel/arch/@/kernel/event_wait.tkb";\n'
EVENT_RESTORE = "    riscv_interrupts_restore(found);\n"
# name, what, the text in event_wait.tkb, its plant, the expected line.
# The control whose boot is plain: see the plugin's note above.
NO_RING = "a notify that rings no sleeping hart"
EVENT_PLANTS = [
    ("event-not-set", "a notify that sets no event",
     "        atomic_word_store(&event_pending[hart], 1);\n", "",
     EVENT_BEFORE),
    ("event-no-ring", NO_RING,
     "            riscv_ipi_send(hart);\n", "", EVENT_ASLEEP),
    ("event-eats-ssip", "a wait that clears SSIP itself", EVENT_RESTORE,
     "    csrw_sip(csrr_sip() & (RISCV_WORD_ONES ^ RISCV_SIP_SSIP));\n"
     + EVENT_RESTORE, EVENT_STOP),
    ("event-sets-sie", "a wait that always ends with SIE set",
     "found: usize = csrr_sstatus();", "found: usize = RISCV_SSTATUS_SIE;",
     EVENT_SIE)]
# trap.tkb plant: a trap return that sets no event.
TRAP_EVENT = ("    // Last: whoever waits must look again at what this trap changed.\n"
              "    riscv_event_trap_return();\n")
# GitHub issue #1841 slice 19: one tick inside el1_preempt_spin's loop.
SPIN_PASS = EVENT_PASS + (b"PASS riscv32 spin: registers survived a tick "
                           b"inside the loop\n")
SPIN_NO_TICK = EVENT_PASS + (b"FAIL riscv32 spin: no single tick during the "
                              b"spin\n")
SPIN_OUTSIDE = EVENT_PASS + (b"FAIL riscv32 spin: the tick's sepc is not "
                              b"inside the loop\n")
SPIN_REGISTER = EVENT_PASS + (b"FAIL riscv32 spin: a register did not "
                               b"survive the tick\n")
# boot.tkb plant: the timer is never armed for the spin. el1_preempt_spin.S
# plants: the loop changes t4, as a trap path that lost it would; the begin
# address is the end's, so no sepc is inside.
SPIN_ARM = ("    riscv_timer_arm(atomic_word_load(&tick_interval) / "
            "SPIN_TICKS_PER_INTERVAL);\n")
SPIN_NO_ARM = "    // " + SPIN_ARM.lstrip()
SPIN_TURN = "    bnez  a0, el1_preempt_spin_begin\n"
SPIN_TURN_T4 = "    li    t4, 0\n" + SPIN_TURN
SPIN_BEGIN = "    la    a0, el1_preempt_spin_begin\n"
SPIN_BEGIN_AT_END = "    la    a0, el1_preempt_spin_end\n"
DMA_PASS = SPIN_PASS + b"PASS riscv32 dma: zicbom clean\n"
# GitHub issue #1844 slice 4: the PLIC claims the UART's THRE interrupt on
# hart 0's S context, and after the source is silenced and the claim
# completed, claims nothing.
PLIC_PASS = DMA_PASS + b"PASS riscv32 plic: claim uart complete\n"
PLIC_NOT_CLAIMED = DMA_PASS + (b"FAIL riscv32 plic: the UART THRE interrupt "
                               b"was not claimed\n")
# boot.tkb plant: the UART source is never enabled on hart 0's context, so
# no claim names it. (A plant that skips the silence before the complete
# is no control here: QEMU 8.2's PLIC latches pending on the line's rising
# edge and does not re-pend a still-asserted line at complete.)
PLIC_ENABLE = "    riscv_plic_source_enable(context, PLIC_UART_SOURCE);\n"
PLIC_NO_ENABLE = "    // riscv_plic_source_enable(context, PLIC_UART_SOURCE);\n"
# GitHub issue #1841 slice 15: Sv32 comes on through
# kernel/arch/riscv/mm/mmu.tkb, and boot.tkb walks the live tables.
MMU_PASS = PLIC_PASS + (b"PASS riscv32 mmu: kernel identity W^X, satp names "
                        b"the root, ASID 0 flushes\n")
MMU_WX_FAIL = PLIC_PASS + (b"FAIL riscv32 mmu: a kernel page is mapped with "
                           b"the wrong permissions\n")
MMU_SATP_FAIL = PLIC_PASS + (b"FAIL riscv32 mmu: satp does not name the root "
                             b"and its ASID\n")
# boot.tkb plants after or before activation: the second RAM megapage made
# writable and executable (the walk must see it), satp switched to ASID 2
# (the satp check must), one store to the kernel text and one jump into
# kernel data (the hart must refuse both; probes.S has the probes).
MMU_ACTIVATE = "    unsafe { kernel_mmu_activate(root_physical, HARNESS_ASID); }\n"
MMU_PLANT_RWX = ("    sv32_mapped(sv32_map_megapage(&sv32_root, "
                 "0x80400000, 0x80400000, Sv32Mapping::KernelRwx));\n"
                 + MMU_ACTIVATE)
MMU_PLANT_ASID = "    unsafe { kernel_mmu_activate(root_physical, 2); }\n"
# A bare write of the same satp value in place of the second activation: no
# flush, so the stale leaf must show (#1841 slice 18). Not a second call to
# mmu_activate_root's old rule by name: a copy of mm/mmu.tkb cannot join
# `module arch`.
MMU_ASID0_FAIL = PLIC_PASS + (b"FAIL riscv32 mmu: activating a root under "
                              b"ASID 0 kept a stale translation\n")
MMU_ASID0_ACTIVATE = "    unsafe { mmu_activate_root(root, 0); }\n"
MMU_ASID0_BARE = "    unsafe { csrw_satp(csrr_satp()); }\n"
MMU_CHECK = "    mmu_check();\n"
MMU_STORE_TEXT = MMU_CHECK + "    unsafe { rv_probe_store(rv_probe_breakpoint_address()); }\n"
MMU_JUMP_DATA = MMU_CHECK + "    unsafe { rv_probe_jump(sv32_root_physical()); }\n"
MMU_PROBE_DECLS = ("extern fn rv_probe_store(address: usize);\n"
                   "extern fn rv_probe_jump(address: usize);\n")
# GitHub issue #1841 slice 20: the process stack window, in
# kernel/arch/riscv/mm/stack_slot.tkb. boot.tkb plants: the second leaf table
# never linked, one slot more than the page count needs, and a store at the
# address just below a mapped stack, which the hart must refuse.
STACKS_PASS = MMU_PASS + (b"PASS riscv32 stacks: 129 slots, two mapped, "
                          b"guard empty, all given back\n")
STACKS_FAIL = MMU_PASS + (b"FAIL riscv32 stacks: the window's slots or "
                          b"mappings are wrong\n")
STACKS_LINK = "    unsafe { mmu_stack_window_link(1, stack_test_page(STACK_TEST_LEAVES + 1)); }\n"
STACKS_OPEN = "    stack_window_open(slots);\n"
STACKS_OPEN_MORE = "    stack_window_open(slots + 1);\n"
STACKS_GUARD = "    return stack_slot_guard_ok(slot)\n"
STACKS_GUARD_STORE = ("    unsafe { rv_probe_store(stack_slot_va(slot) + 0xFFC); }\n"
                      + STACKS_GUARD)
STACKS_GUARD_VA = 0xC0000FFC
# GitHub issue #1841 slice 21: platform_memory_detect over the ROM's DTB.
MEMORY_PASS = STACKS_PASS + (b"PASS riscv32 memory: the DTB names 8 MiB at "
                             b"0x80000000\n")
MEMORY_FAIL = STACKS_PASS + b"FAIL riscv32 memory: the DTB's RAM was not read\n"
# entry.S plant: the DTB address is not kept.
START_DTB = "    sw    s1, 0(t0)\n"
# GitHub issue #1841 slice 25: kernel/arch/riscv/kernel/user_entry.S run by
# kernel/tests/riscv32_kernel/context_check.tkb. Plants in the assembly: one
# register kept in another's word, a resume that keeps the resumer's sp and a
# departure that opens interrupts; and a frame restore without its hook, whose
# order test/test_takibi.ml pins.
CONTEXT_PASS = MEMORY_PASS + (b"PASS riscv32 contexts: idle, swap, close "
                              b"slot, hooked frame\n")
CONTEXT_FAIL = MEMORY_PASS + (b"FAIL riscv32 contexts: a kernel context did "
                              b"not come back whole\n")
CONTEXT_FRAME_FAIL = MEMORY_PASS + (b"FAIL riscv32 contexts: the hooked frame "
                                    b"did not resume as written\n")
CONTEXT_PLANTS = [
    ("context-register", "a context that loses s11",
     "    \\op     s11, 48(\\base)\n", "    \\op     s11, 44(\\base)\n",
     CONTEXT_FAIL),
    ("context-close-sp", "a close slot resumed on the resumer's stack",
     "    lw      sp, CONTEXT_CLOSE_SP(t0)\n", "", CONTEXT_FAIL),
    ("context-open", "a departure to idle with interrupts open",
     "idle_stack_enter:\n    csrci   sstatus, 2\n",
     "idle_stack_enter:\n    csrsi   sstatus, 2\n", CONTEXT_FAIL)]
CONTEXT_CHECK = os.path.join(HARNESS, "context_check.tkb")
CONTEXT_USE = 'use "kernel/tests/riscv32_kernel/context_check.tkb";\n'
CONTEXT_HOOK = "    after_switch: context_after_switch;\n"
LOAD_FAULT = CONTEXT_PASS + b"FAIL riscv32 user: load page fault\n"
STVAL_FAULT = CONTEXT_PASS + b"FAIL riscv32 user: page fault with an unexpected stval\n"
INSN_FAULT = CONTEXT_PASS + b"FAIL riscv32 user: instruction page fault\n"
RING_BROKEN = TRAPS_PASS + b"FAIL riscv32 ipi: the ring did not come back in order\n"
RING_NO_SSWI = TRAPS_PASS + b"FAIL riscv32 ipi: no ACLINT SSWI in the DTB\n"
RING_TWO_HARTS = TRAPS_PASS + b"FAIL riscv32 ipi: the DTB does not describe 4 harts\n"
# boot.tkb plant: a released hart parks without passing the ring on.
RING_SEND = "    riscv_ipi_send(next);\n"
RING_DROP = "    // riscv_ipi_send(next);\n"
# boot.tkb plant (#1675): released harts never arm their own timer.
OWN_TICKS = "    own_ticks(hartid);\n"
NO_OWN_TICKS = "    // own_ticks(hartid);\n"
# boot.tkb plants (#1881) the image check must refuse before any boot: the
# #1875 racy shape (SIE set around the flag loop) and the removed
# riscv_wait_for_interrupt (a wfi outside the wait helpers) brought back.
TRAPS_WAIT = ("    while (riscv_trap_timer_count(0) == 0) {\n"
              "        riscv_wait_then_take_interrupt();\n")
TRAPS_WAIT_SIE_SET = "    riscv_interrupts_on();\n" + TRAPS_WAIT
TRAPS_WAIT_OLD_HELPER = ("    while (riscv_trap_timer_count(0) == 0) {\n"
                         "        riscv_wait_for_interrupt();\n")
OLD_HELPER = "\nfn riscv_wait_for_interrupt() {\n    wfi();\n}\n"
# GitHub issue #1628 (W1, W2): the same harness on the takibi-hardware SoC
# (soc_i9) in its Verilator simulation, one hart, through the SoC's Linux
# boot ROM: an Image header in front of entry.S, no finisher and no SSWI
# (kernel/tests/riscv32_kernel_soc/harness.tkb). Per platform: the root,
# whether the SoC is built with the framebuffer, the expected lines and
# the cycle bound. The simulation runs through run_riscv32_bare_qemutest's
# boot_soc (the hardware.lock checkout, lockstep on), whose log keeps the
# simulator's lockstep and OK lines.
SOC_DIR = os.path.join(ROOT, "kernel", "tests", "riscv32_kernel_soc")
SOC_HEADER = os.path.join(SOC_DIR, "header.S")
SOC_LINK = os.path.join(SOC_DIR, "link_soc_i9.ld")
SOC_USER = b"user: hello from U-mode\n" + b"PASS riscv32 user: write exit\n"
SOC_FB_LINE = b"fb 640x480 sum 126ca648 frames ok\n"
SOC_PLATFORMS = {
    "soc": {"main": os.path.join(SOC_DIR, "soc_i9.tkb"), "fb": False,
            "expected": TRAPS_PASS + SOC_USER, "cycles": 4000000},
    "soc-fb": {"main": os.path.join(SOC_DIR, "soc_i9_fb.tkb"), "fb": True,
               "expected": TRAPS_PASS + SOC_FB_LINE + SOC_USER,
               "cycles": 30000000},
    # GitHub issue #1628 stage a: slides, and keys that change them. The
    # expected lines come from the slide file (slides_expected).
    "soc-slides": {"main": os.path.join(SOC_DIR, "soc_i9_slides.tkb"),
                   "fb": True, "slides": True, "cycles": 120000000},
}
# The slide file soc_i9_slides.tkb embeds, written before every compile: the
# test slides, or the file TAKIBI_SLIDES names (scripts/fpga_i9.sh).
SLIDES_FILE = os.path.join(ROOT, "kernel", "build", "slides", "deck.tks")
# What the simulator types, a line at each prompt, and the slide each line
# leads to: x is no key, and n on the last of the three slides does nothing.
SLIDES_TYPED = [("n", 2), ("xn", 3), ("np", 2), ("f", 1)]
SOC_TIMEOUT = 900.0
# Three slides drawn and read back take about 700 s on a quiet host.
SLIDES_TIMEOUT = 1800.0
# A hung start's bound: past the passing run's traps line (~1M cycles).
SOC_HANG_CYCLES = 2000000
SMP = 4
# GitHub issue #1870: guest time from the instruction count, not the host
# clock. Without it QEMU's multi-threaded TCG runs each hart on its own host
# thread and the timebase follows the host's clock, so on a loaded host a
# descheduled hart misses hart 0's 100 ms ring wait or the 100-tick timers
# wait (measured: 13 of 120 runs failed at load ~160 on 24 cores). The
# hangs seen then were not QEMU's: boot.tkb checked its flag with SIE set
# and then ran wfi, so a timer taken in between left the hart asleep with
# nothing more to come (GitHub issue #1875, fixed by
# riscv_wait_then_take_interrupt; it hung with thread=single too). With -icount the harts run round robin on one thread and time
# advances 1 ns per instruction (shift=0), warping over idle WFI
# (sleep=off), so every wait is a fixed instruction budget whatever the
# host load: 0 of 120 runs failed at the same load.
ICOUNT = ["-icount", "shift=0,sleep=off"]
MACHINE = "virt,aclint=on"
# GitHub issue #1867 (decision A'): Zicbom with the 32-byte block size
# Target_info gives riscv32's DMA_CACHE_LINE.
CPU = "rv32,sstc=on,zicbom=true,cbom_blocksize=32"
# boot.tkb plants: the write ecall becomes lw t0, 0(zero); the user code
# page loses its U bit.
USER_WRITE_ECALL = "    0x00000073, // ecall (write)\n"
USER_LOAD_ZERO = "    0x00002283, // lw t0, 0(zero)\n"
# The same load at address 4: still a kernel page, but not the stval the
# kernel expects.
USER_LOAD_FOUR = "    0x00402283, // lw t0, 4(zero)\n"
USER_MAPPING = "Sv32Mapping::UserCode;"
USER_MAPPING_NO_U = "Sv32Mapping::UserCodeWithoutU;"
M_STOP = b"!M00000009\n"
# One byte changed, built at run time rather than spelled out.
WRONG = EXPECTED.replace(b"entry", b"entrY")
TIMEOUT = 10.0
HANG_TIMEOUT = 3.0
HANG_START = """    .section .text.boot, "ax"
    .globl _start
_start:
    j _start
    /* Never reached: the images link the program that calls it. */
    .globl boot_dtb_address_read_asm
boot_dtb_address_read_asm:
    ret
"""
# A kernel whose first instruction is an ecall from S-mode: not delegated,
# so the ROM's M-mode stop must report mcause 9.
ECALL_START = """    .section .text.boot, "ax"
    .globl _start
_start:
    bnez a0, 1f
    ecall
1:  j 1b
    /* Never reached: the images link the program that calls it. */
    .globl boot_dtb_address_read_asm
boot_dtb_address_read_asm:
    ret
"""
# probes.S breaking twice: the trap counts must catch it.
PROBE_EBREAK = "    ebreak\n"
PROBE_TWICE = "    ebreak\n    ebreak\n"
# GitHub issue #1844 slice 3: the illegal-instruction probe planted to load
# from address 0 (no device there: a load access fault, scause 5, which
# the trap path does not handle) must print the unexpected-trap line and
# the riscv exception evidence naming scause, sepc (the probe's address)
# and stval, and park.
PROBE_ILLEGAL = "    csrr  t0, mhartid\n"
PROBE_LOAD_ZERO = "    lw    t0, 0(zero)\n"
UNEXPECTED = BOOT + b"FAIL riscv32 traps: unexpected trap\n"
# GitHub issue #1928: the SoC's control. Its boot ROM sits at address 0,
# and an access fault stops the lockstep reference model, so the probe
# loads a word from the misaligned address 2 instead: a load address
# misaligned trap (scause 4, delegated to S by the ROM's medeleg, stval
# 2) the trap path does not handle.
PROBE_LOAD_MISALIGNED = "    lw    t0, 2(zero)\n"


def exception_evidence_line(kernel, symbol, scause, stval):
    """The line riscv_exception_evidence prints for a trap at `symbol`;
    ddb_put_hex prints 16 digits on every arch (#1927): eight leading
    zeros on riscv32. stval is a number or a symbol's name."""
    if isinstance(stval, str):
        stval = symbol_address(kernel, stval)
    return (b"riscv exception: scause=0x%016x sepc=0x%016x stval=0x%016x\n"
            % (scause, symbol_address(kernel, symbol), stval))


def symbol_address(kernel, symbol):
    nm = subprocess.run(["llvm-nm-20", kernel], capture_output=True,
                        text=True, check=True).stdout
    found = [int(w[0], 16) for w in (l.split() for l in nm.splitlines())
            if len(w) == 3 and w[2] == symbol]
    if len(found) != 1:
        raise SystemExit("FAIL riscv32-kernel-qemu-controls: %s not once "
                         "in %s" % (symbol, kernel))
    return found[0]


# The stand-in ROM without its drop to S-mode: mret replaced by a plain
# jump to mepc, so the kernel starts in M-mode.
ROM_MRET = "    mret\n"
ROM_STAY_M = "    csrr  t0, mepc\n    jr    t0\n"


def run(cmd, cwd=ROOT):
    proc = subprocess.run(cmd, capture_output=True, text=True, cwd=cwd)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        raise SystemExit("FAIL riscv32-kernel-qemu: exit %d: %s"
                         % (proc.returncode, " ".join(cmd)))
    # The image check's own PASS line (#1676) belongs in the lane log.
    for line in proc.stdout.splitlines():
        if line.startswith("PASS "):
            print(line)


def assemble(src, out):
    run(["llvm-mc-20", "--triple=" + TRIPLE, "--mattr=+m,+a", "--filetype=obj",
         src, "-o", out])


def build_rom(out, rom_text=None):
    os.makedirs(out, exist_ok=True)
    src = ROM_SRC
    if rom_text is not None:
        src = os.path.join(out, "planted_rom.S")
        with open(src, "w") as f:
            f.write(rom_text)
    obj = os.path.join(out, "rom.o")
    assemble(src, obj)
    elf = os.path.join(out, "rom.elf")
    run(["ld.lld-20", "-T", ROM_LD, obj, "-o", elf])
    return elf


def build_planted_arch(takibi, lane, out, name, source, use, main_text,
                       needle, plant):
    """A kernel whose boot.tkb uses a copy of the arch file `source` with
    `needle` (once in it) replaced by `plant` (#1892, #1894)."""
    with open(source) as f:
        text = f.read()
    if text.count(needle) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, needle, source))
    plant_dir = os.path.join(out, name)
    os.makedirs(plant_dir, exist_ok=True)
    plant_file = os.path.join(plant_dir, os.path.basename(source))
    with open(plant_file, "w") as f:
        # Outside the arch tree, so its own use names the arch tree by @
        # (scripts/check_arch_neutral_uses.py, #1561).
        f.write(text.replace(needle, plant)
                .replace('"kernel/arch/riscv/', '"kernel/arch/@/'))
    plant_use = 'use "%s";\n' % os.path.relpath(plant_file, ROOT).replace(
        os.sep, "/")
    return build_kernel(takibi, plant_dir,
                        main_text=main_text.replace(use, plant_use))


def write_slides():
    given = os.environ.get("TAKIBI_SLIDES")
    if given:
        with open(given, "rb") as f:
            data = f.read()
        slides.read_deck(data, given)
    else:
        data = slides.pack_deck(slides.test_deck())
    slides.write_file(SLIDES_FILE, data)


def slides_expected(deck):
    """soc_i9_slides.tkb's lines for SLIDES_TYPED."""
    out, count = TRAPS_PASS, len(deck.slides)
    for draw, number in enumerate([1] + [n for _, n in SLIDES_TYPED], 1):
        out += (b"> " if draw > 1 else b"") + b"slide %d/%d draw %d sum %08x\n" % (
            number, count, draw,
            slides.shown_sum(deck.shape, deck.slides[number - 1]))
    return out


def build_planted_event(takibi, lane, out, name, main_text, needle, plant):
    """A kernel with a planted copy of event_wait.tkb, which boot.tkb and
    trap.tkb both use, so trap.tkb is copied too, to name the plant (#85)."""
    with open(EVENT_WAIT) as f:
        text = f.read()
    if text.count(needle) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, needle, EVENT_WAIT))
    plant_dir = os.path.join(out, name)
    os.makedirs(plant_dir, exist_ok=True)
    plant_file = os.path.join(plant_dir, "event_wait.tkb")
    with open(plant_file, "w") as f:
        f.write(text.replace(needle, plant))
    plant_use = 'use "%s";\n' % os.path.relpath(plant_file, ROOT).replace(
        os.sep, "/")
    return build_planted_arch(takibi, lane, out, name, TRAP, TRAP_USE,
                              main_text.replace(EVENT_USE, plant_use),
                              EVENT_USE, plant_use)


def caller_rules(main):
    """The caller table (#2489) for a maintained root. A planted root lies
    under kernel/build, and the table names callers by file."""
    path = os.path.relpath(os.path.join(ROOT, main), ROOT)
    if not path.startswith("kernel/tests/"):
        return []
    return ["--kernel-allowed-callers", "scripts/allowed_callers.tsv"]


def compile_main(takibi, main, obj, platform):
    """The takibi step alone: main.tkb to an RV32 object."""
    if platform and platform.get("slides"):
        write_slides()
    features = "+m,+a" if platform else "+m,+a,+zicbom"
    # GitHub issue #2133: each function must also lower to the common IR.
    run([takibi, main, "--facts", obj + ".facts", "--require-ir",
         "--target", TRIPLE, "--features", features, "--regions",
         "--arch-dir", "kernel/arch/riscv",
         "--external-entry", "main", "--external-entry", "secondary_main",
         *[arg for root in TRAP_ROOTS for arg in ("--external-entry", root)],
         "--check-unused-file", main, "-o", obj] + caller_rules(main))
    run([sys.executable, os.path.join(ROOT, "scripts", "buildcheck_ir_coverage.py"),
         obj + ".facts"])


def build_kernel(takibi, out, start_text=None, probes_text=None,
                 main_text=None, platform=None, image_check=True,
                 spin_text=None, user_entry_text=None):
    """Link the kernel; platform is a SOC_PLATFORMS entry (#1628), or None
    for QEMU virt. A SoC kernel is returned as the flat image its boot ROM
    copies."""
    os.makedirs(out, exist_ok=True)
    obj = os.path.join(out, "boot.o")
    main = platform["main"] if platform else MAIN
    if main_text is not None:
        # Inside the checkout: use paths are checkout-relative.
        if os.path.relpath(out, ROOT).startswith(".."):
            raise SystemExit("FAIL riscv32-kernel-qemu: build dir %s outside %s"
                             % (out, ROOT))
        main = os.path.join(out, "planted_boot.tkb")
        with open(main, "w") as f:
            f.write(main_text)
    # Zicbom only on QEMU virt (#1867): the takibi-hardware core does not
    # implement it yet (takibi-hardware issue filed from #1867).
    compile_main(takibi, main, obj, platform)
    start = os.path.join(ARCH_BOOT, "entry.S")
    if start_text is not None:
        start = os.path.join(out, "planted_entry.S")
        with open(start, "w") as f:
            f.write(start_text)
    start_o = os.path.join(out, "entry.o")
    assemble(start, start_o)
    probes = PROBES
    if probes_text is not None:
        probes = os.path.join(out, "planted_probes.S")
        with open(probes, "w") as f:
            f.write(probes_text)
    probes_o = os.path.join(out, "probes.o")
    assemble(probes, probes_o)
    caller_o = os.path.join(out, "caller_frame.o")
    assemble(CALLER_FRAME, caller_o)
    split_o = os.path.join(out, "kernel_trap.o")
    assemble(TRAP_SPLIT, split_o)
    arch_o = [caller_o, split_o]
    if not platform:
        spin = SPIN
        if spin_text is not None:
            spin = os.path.join(out, "planted_el1_preempt_spin.S")
            with open(spin, "w") as f:
                f.write(spin_text)
        arch_o.append(os.path.join(out, "el1_preempt_spin.o"))
        assemble(spin, arch_o[-1])
        user_entry = USER_ENTRY
        if user_entry_text is not None:
            user_entry = os.path.join(out, "planted_user_entry.S")
            with open(user_entry, "w") as f:
                f.write(user_entry_text)
        for source, name in ((user_entry, "user_entry.o"),
                             (CONTEXT_PROBE, "context_probe.o")):
            arch_o.append(os.path.join(out, name))
            assemble(source, arch_o[-1])
    head_o = []
    if platform:
        head_o = [os.path.join(out, "header.o")]
        assemble(SOC_HEADER, head_o[0])
    link = SOC_LINK if platform else os.path.join(ARCH_BOOT, "link_qemu.ld")
    elf = os.path.join(out, "kernel.elf")
    run(["ld.lld-20", "-T", link] + head_o + [start_o, probes_o] + arch_o + [obj, "-o", elf])
    # GitHub issue #1676: the sret path and assembly entries, on the image.
    # A planted entry.S (hung start, S-mode ecall) is meant not to enter
    # Takibi, so only the real entry.S is held to the declared entries.
    if start_text is None and image_check:
        run([sys.executable, os.path.join(ROOT, "scripts",
                                          "buildcheck_riscv32_asm_invariants.py"),
             elf, "--takibi-object", obj, "--asm-entries",
             ASM_ENTRIES + ("" if platform else USER_ENTRY_ENTRIES),
             "--trap-entry", TRAP_ENTRY, "--wfi-symbols", WFI_SYMBOLS, start_o, probes_o] + arch_o + head_o)
    if platform:
        image = os.path.join(out, "kernel.bin")
        run(["llvm-objcopy-20", "-O", "binary", elf, image])
        return image
    return elf


# GitHub issue #1880: on a timeout the runner asks QEMU's gdbstub for each
# hart's state before killing it, so a hung boot names where every hart
# stopped (#1875 needed gdb attached by hand). The globals are read only
# when the image has them.
DUMP_REGS = ("pc", "sstatus", "sie", "sip")
DUMP_GLOBALS = ("ring_count", "tick_interval", "riscv_trap_software_interrupts")
DUMP_TIMEOUT = 30.0
# QEMU 8.2's gdbstub does not list stimecmp (Sstc's predicate fails when
# its CSR description is built), so each hart, alone, steps through
# "csrr a0, stimecmp; csrr a1, stimecmph" written over its own pc. That
# clobbers the guest, which is killed next, so it comes after every read.
CSRR_STIMECMP = (0x14D02573, 0x15D025F3)
DUMP_STEP = """thread {thread}
set $o = $pc
set *(unsigned int *)$o = {lo:#x}
set *(unsigned int *)($o + 4) = {hi:#x}
stepi
stepi
if $pc == $o + 8
printf "hart {hart} stimecmp=0x%08x%08x\\n", $a1, $a0
else
printf "hart {hart} stimecmp=trapped\\n"
end
"""


def qemu_threads(pid, wall):
    """One line: what each QEMU thread did by a timeout, read before the
    hart dump touches the guest. A hart that spins shows CPU seconds near
    `wall`; a guest asleep in wfi, or a host that did not run QEMU, shows
    few (GitHub issue #2131: the dump alone does not tell them apart)."""
    hz = os.sysconf("SC_CLK_TCK")
    threads = []
    try:
        for tid in sorted(os.listdir("/proc/%d/task" % pid), key=int):
            task = "/proc/%d/task/%s/" % (pid, tid)
            with open(task + "stat") as f:
                fields = f.read().rsplit(")", 1)[1].split()
            with open(task + "wchan") as f:
                wait = f.read()
            threads.append("%s %.2fs %s" % (
                fields[0], (int(fields[11]) + int(fields[12])) / hz, wait))
        with open("/proc/loadavg") as f:
            load = f.read().split()[0]
    except OSError as e:
        return "qemu threads: not read: %s" % e
    return ("qemu threads after %.1fs (state, CPU, wait): %s; host load %s"
            % (wall, ", ".join(threads), load))


def hart_dump(kernel, sock, smp):
    """The gdbstub's view of every hart (DUMP_REGS and stimecmp) and the
    ring and tick globals, or a line naming why it could not be read. The
    step that reads stimecmp never ends on a hart asleep in wfi, so what
    gdb printed before it is kept when gdb is stopped."""
    cmds = ["set architecture riscv:rv32", "set pagination off",
            "set confirm off", "file " + kernel, "target remote " + sock]
    for hart in range(smp):
        cmds.append("thread %d" % (hart + 1))
        cmds += ['printf "hart %d %s=0x%%08x\\n", $%s' % (hart, reg, reg)
                 for reg in DUMP_REGS]
    # The image has symbols but no debug types: read words at their address.
    cmds += ['printf "%s=0x%%08x\\n", *(unsigned int *)&%s' % (g, g)
             for g in DUMP_GLOBALS]
    cmds.append('printf "riscv_trap_timer_ticks=%s\\n", %s'
                % (" ".join(["%d"] * smp),
                   ", ".join("((unsigned int *)&riscv_trap_timer_ticks)[%d]" % i
                             for i in range(smp))))
    # scheduler-locking-waiver: each hart steps only the two csrr written
    # at its own pc, which take no lock, and the guest is killed after.
    cmds.append("set scheduler-locking on")
    cmds.append("python gdb.flush()")
    script = "\n".join(cmds) + "\n" + "".join(
        DUMP_STEP.format(thread=hart + 1, hart=hart, lo=CSRR_STIMECMP[0],
                         hi=CSRR_STIMECMP[1]) for hart in range(smp)) + "kill\n"
    path = sock + ".gdb"
    with open(path, "w") as f:
        f.write(script)
    cut = None
    try:
        proc = subprocess.run(["gdb-multiarch", "-batch", "-nx", "-x", path],
                              capture_output=True, text=True,
                              timeout=DUMP_TIMEOUT, stdin=subprocess.DEVNULL)
        printed = proc.stdout
    except OSError as e:
        return "hart dump failed: %s" % e
    except subprocess.TimeoutExpired as e:
        cut = "gdb was stopped after %.0fs" % DUMP_TIMEOUT
        printed = (e.stdout or b"").decode(errors="replace")
    harts = {}
    rest = []
    for line in printed.splitlines():
        words = line.split()
        if len(words) == 3 and words[0] == "hart":
            harts.setdefault(words[1], []).append(words[2])
        elif "=" in line and line.split("=")[0] in DUMP_GLOBALS + (
                "riscv_trap_timer_ticks",):
            rest.append(line)
    lines = ["hart %s %s" % (h, " ".join(v)) for h, v in sorted(harts.items())]
    if not lines:
        return "hart dump failed: %s" % (
            cut or "gdb %d: %s" % (proc.returncode,
                                   proc.stderr.strip()[-500:]))
    if cut:
        rest.append("hart dump cut short: %s" % cut)
    return "\n".join(["hart state at the timeout (gdbstub):"] + lines + rest)


# QEMU's RAM is all 0 at power-on; the board's SDRAM is not, and a kernel that
# read a word before writing it stopped there alone (GitHub issue #2514).
RAM_BASE, RAM_BYTES = 0x80000000, 8 << 20
DTB_AT = 0x80600000     # where QEMU 8.2 puts its DTB with -m 8M
DTB_ROOM = 0x4000       # QEMU refuses to start if a loader's file reaches it


def used_bytes():
    """What each byte of RAM holds at the start; none is 0."""
    return random.Random(2514).randbytes(RAM_BYTES).replace(b"\0", b"\xa5")


def used_ram(kernel):
    """QEMU arguments that start the ELF `kernel` in RAM that has been used:
    no byte is 0 from the end of what the file holds, so in .bss, the stacks
    and every page above, except near QEMU's DTB (used_bytes). The ELF that is booted is a copy whose segments end with the
    file's bytes, since QEMU zeroes the rest of a segment itself."""
    with open(kernel, "rb") as f:
        image = bytearray(f.read())
    phoff, = struct.unpack_from("<I", image, 28)
    phentsize, phnum = struct.unpack_from("<HH", image, 42)
    end = 0
    for at in range(phoff, phoff + phnum * phentsize, phentsize):
        kind, _, _, paddr, filesz, _ = struct.unpack_from("<6I", image, at)
        if kind == 1:  # PT_LOAD
            struct.pack_into("<I", image, at + 20, filesz)
            end = max(end, paddr + filesz)
    if not RAM_BASE < end < DTB_AT:
        raise SystemExit("FAIL riscv32: %s ends at %#x" % (kernel, end))
    booted = kernel + ".used-ram"
    with open(booted, "wb") as f:
        f.write(image)
    arguments = []
    for low, high in ((end, DTB_AT), (DTB_AT + DTB_ROOM, RAM_BASE + RAM_BYTES)):
        path = "%s.%x" % (booted, low)
        with open(path, "wb") as f:
            f.write(used_bytes()[low - RAM_BASE:high - RAM_BASE])
        arguments += ["-device", "loader,file=%s,addr=%#x,force-raw=on"
                      % (path, low)]
    return arguments + ["-kernel", booted]


def boot(rom, kernel, expected, timeout, parks=False, machine=MACHINE,
         smp=SMP, cpu=CPU, aligned=True):
    """Return (refusal or None, transcript, seconds). With parks, the
    guest is expected to stop without the finisher: the run must time out
    with exactly `expected` on the UART. A refusal at a timeout ends with
    hart_dump's lines."""
    env = dict(os.environ, TAKIBI_QEMU_ARCH="riscv32")
    # A unix socket path is at most 107 bytes: not under the build dir.
    sockdir = tempfile.mkdtemp(prefix="rv32gdb")
    sock = os.path.join(sockdir, "gdb")
    t0 = time.monotonic()
    proc = subprocess.Popen(
        [QEMU, "-machine", machine, "-cpu", cpu,
         "-m", "8M", "-smp", str(smp)] + ICOUNT + ["-bios", rom] + used_ram(kernel)
        + (qemu_alignment.arguments(kernel) if aligned else []) + [
         "-nographic", "-monitor", "none", "-serial", "stdio",
         "-chardev", "socket,id=gdb0,path=%s,server=on,wait=off" % sock,
         "-gdb", "chardev:gdb0"],
        env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE)
    try:
        try:
            stdout, stderr = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            secs = time.monotonic() - t0
            # The guest still runs: dump, then kill and read the pipe.
            threads = qemu_threads(proc.pid, secs)
            dump = hart_dump(kernel, sock, smp)
            proc.kill()
            out, _ = proc.communicate()
            if parks and out == expected:
                return (None, out, secs)
            return ("no finisher exit within %.0fs (transcript %r)\n%s\n%s"
                    % (timeout, out, threads, dump), out, secs)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()
        shutil.rmtree(sockdir, ignore_errors=True)
    secs = time.monotonic() - t0
    if parks:
        return ("exited, expected to park: %r" % stdout, stdout, secs)
    if proc.returncode != 0:
        return ("qemu exit %d: %s" % (proc.returncode,
                                      stderr.decode(errors="replace").strip()),
                stdout, secs)
    if stdout != expected:
        return ("transcript %r, expected %r" % (stdout, expected),
                stdout, secs)
    return (None, stdout, secs)


def check_hang_dump(refusal, kernel):
    """#1880 control: the hung start (j _start) must be refused with all
    four harts' registers, hart 0's pc at _start, and the globals."""
    nm = subprocess.run(["llvm-nm-20", kernel], capture_output=True,
                        text=True, check=True).stdout
    start = [l.split()[0] for l in nm.splitlines() if l.endswith(" _start")]
    if len(start) != 1:
        return "no single _start in %s" % kernel
    lines = refusal.splitlines()
    for hart in range(SMP):
        want = ["hart %d" % hart] + ["%s=0x" % r
                                     for r in DUMP_REGS + ("stimecmp",)]
        if not any(l.startswith(want[0] + " ")
                   and all(w in l for w in want[1:]) for l in lines):
            return "no line with %s" % " ".join(want)
    if "hart 0 pc=0x%08x " % int(start[0], 16) not in refusal:
        return "hart 0 not at _start 0x%s" % start[0]
    for g in DUMP_GLOBALS + ("riscv_trap_timer_ticks",):
        if g + "=" not in refusal:
            return "no %s" % g
    return None


def check_main_anchors(main_text):
    """Each text of boot.tkb that --controls replaces stands in it once."""
    for needle in (USER_WRITE_ECALL, USER_MAPPING, RING_SEND, OWN_TICKS,
                   PLIC_ENABLE, SPIN_ARM, MMU_ACTIVATE, MMU_CHECK, TRAPS_WAIT,
                   FRAME_POINTER_USE, FRAME_RESUME_USE, MMU_ASID0_ACTIVATE,
                   STACKS_LINK, STACKS_OPEN, STACKS_GUARD, WINDOW_READ,
                   STOPS_UNMASK_CALL, EVENT_USE):
        if main_text.count(needle) != 1:
            raise SystemExit("FAIL riscv32-kernel-qemu-controls: %r not once "
                             "in %s" % (needle, MAIN))


def main(argv):
    args = argv[1:]
    # GitHub issue #1972: --compile-only runs only the takibi step of a SoC
    # platform's kernel (no assembler, linker or simulator), so langcheck
    # sees a compile error in a SoC-only driver (fb.tkb) without the lane.
    compile_only = bool(args) and args[0] == "--compile-only"
    if compile_only:
        args.pop(0)
    controls = bool(args) and args[0] == "--controls"
    if controls:
        args.pop(0)
    platform = None
    if len(args) == 4 and args[0] == "--platform" and args[1] in SOC_PLATFORMS:
        platform = args[1]
        args = args[2:]
    if len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    takibi, out = os.path.abspath(args[0]), os.path.abspath(args[1])
    if compile_only:
        # GitHub issue #1973: without --platform, the QEMU virt kernel's
        # takibi step (boot.tkb), which riscvcheck runs only on some tiers.
        if controls:
            print(__doc__, file=sys.stderr)
            return 2
        # GitHub issue #2137: a change of boot.tkb that a plant's anchor does
        # not follow is seen here, not first in the slow controls lane.
        if not platform:
            with open(MAIN) as f:
                check_main_anchors(f.read())
        os.makedirs(out, exist_ok=True)
        main_src = SOC_PLATFORMS[platform]["main"] if platform else MAIN
        compile_main(takibi, main_src, os.path.join(out, "boot.o"),
                     SOC_PLATFORMS[platform] if platform else None)
        print("PASS riscv32-kernel-%s-compile: %s compiles for riscv32"
              % (platform or "qemu", os.path.relpath(main_src, ROOT)))
        return 0
    if platform:
        return main_soc(takibi, out, platform, controls)
    lane = "riscv32-kernel-qemu"
    # The lane's images before the lease (#2486); --controls builds its
    # plants under it, between their boots.
    rom, kernel = build_then_lease(
        lambda: [build_rom(os.path.join(out, "rom")),
                 build_kernel(takibi, os.path.join(out, "kernel"))],
        os.path.join(out, "images.json"), SMP)
    bad, text, secs = boot(rom, kernel, EXPECTED, TIMEOUT)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (lane, bad), file=sys.stderr)
        return 1
    print("passed in %.2fs" % secs)
    bad, _, secs = boot(rom, kernel, EXPECTED, TIMEOUT, aligned=False)
    if bad:
        print("FAIL %s: without the alignment plugin: %s" % (lane, bad),
              file=sys.stderr)
        return 1
    print("passed without the alignment plugin in %.2fs" % secs)
    if not controls:
        report_pass(lane, "the boot ROM dropped to S-mode; a breakpoint, an "
                    "illegal instruction and a timer interrupt went through "
                    "the generated sret path; an ACLINT SSWI IPI went round "
                    "four harts; el1_preempt_spin's registers survived a "
                    "tick inside its loop; dma_prepare_tx ran Zicbom cbo.clean; "
                    "the arch mmu API's kernel identity kept W^X; "
                    "a user program ran under Sv32 "
                    "and exited in %.2fs" % secs, boots=2)
        return 0
    run([sys.executable, os.path.join(ROOT, "scripts",
                                      "buildcheck_riscv32_asm_invariants.py"),
         "--controls"])
    with open(ROM_SRC) as f:
        rom_text = f.read()
    if rom_text.count(ROM_MRET) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, ROM_MRET, ROM_SRC))
    stay_m = build_rom(os.path.join(out, "rom-stay-m"),
                       rom_text.replace(ROM_MRET, ROM_STAY_M))
    hang = build_kernel(takibi, os.path.join(out, "hang"), HANG_START)
    ecall = build_kernel(takibi, os.path.join(out, "ecall"), ECALL_START)
    with open(PROBES) as f:
        probes_text = f.read()
    for needle in (PROBE_EBREAK, PROBE_ILLEGAL):
        if probes_text.count(needle) != 1:
            raise SystemExit("FAIL %s-controls: %r not once in %s"
                             % (lane, needle, PROBES))
    twice = build_kernel(takibi, os.path.join(out, "twice"),
                         probes_text=probes_text.replace(PROBE_EBREAK,
                                                         PROBE_TWICE))
    access_fault = build_kernel(takibi, os.path.join(out, "access-fault"),
                                probes_text=probes_text.replace(
                                    PROBE_ILLEGAL, PROBE_LOAD_ZERO))
    access_fault_evidence = UNEXPECTED + exception_evidence_line(
        access_fault, "rv_probe_illegal", 5, 0)
    with open(MAIN) as f:
        main_text = f.read()
    check_main_anchors(main_text)
    for name, text, want in [
            ("SIE set around a flag loop (#1875)",
             main_text.replace(TRAPS_WAIT, TRAPS_WAIT_SIE_SET),
             "traps_check calls riscv_wait_then_take_interrupt and reaches "
             "riscv_interrupts_on"),
            ("riscv_wait_for_interrupt brought back",
             main_text.replace(TRAPS_WAIT, TRAPS_WAIT_OLD_HELPER) + OLD_HELPER,
             "in riscv_wait_for_interrupt: not one of the wait helpers")]:
        d = os.path.join(out, "wfi-" + name.split()[0].lower())
        build_kernel(takibi, d, main_text=text, image_check=False)
        proc = subprocess.run(
            [sys.executable, os.path.join(ROOT, "scripts",
                                          "buildcheck_riscv32_asm_invariants.py"),
             os.path.join(d, "kernel.elf"), "--takibi-object",
             os.path.join(d, "boot.o"), "--asm-entries", ASM_ENTRIES,
             "--trap-entry", TRAP_ENTRY, "--wfi-symbols", WFI_SYMBOLS,
             os.path.join(d, "entry.o"), os.path.join(d, "probes.o"),
             os.path.join(d, "kernel_trap.o")],
            capture_output=True, text=True, cwd=ROOT)
        if proc.returncode == 0 or want not in proc.stderr:
            print("FAIL %s-controls: the image check did not refuse %s "
                  "with %r:\n%s" % (lane, name, want, proc.stderr),
                  file=sys.stderr)
            return 1
        print("image check refused %s" % name)
    load_zero = build_kernel(takibi, os.path.join(out, "load-zero"),
                             main_text=main_text.replace(USER_WRITE_ECALL,
                                                         USER_LOAD_ZERO))
    load_four = build_kernel(takibi, os.path.join(out, "load-four"),
                             main_text=main_text.replace(USER_WRITE_ECALL,
                                                         USER_LOAD_FOUR))
    no_u = build_kernel(takibi, os.path.join(out, "no-u"),
                        main_text=main_text.replace(USER_MAPPING,
                                                    USER_MAPPING_NO_U))
    ring_drop = build_kernel(takibi, os.path.join(out, "ring-drop"),
                             main_text=main_text.replace(RING_SEND, RING_DROP))
    no_ticks = build_kernel(takibi, os.path.join(out, "no-own-ticks"),
                            main_text=main_text.replace(OWN_TICKS,
                                                        NO_OWN_TICKS))
    plic_off = build_kernel(takibi, os.path.join(out, "plic-no-enable"),
                            main_text=main_text.replace(PLIC_ENABLE,
                                                        PLIC_NO_ENABLE))
    spin_no_tick = build_kernel(takibi, os.path.join(out, "spin-no-tick"),
                                main_text=main_text.replace(SPIN_ARM,
                                                            SPIN_NO_ARM))
    with open(SPIN) as f:
        spin_text = f.read()
    for needle in (SPIN_TURN, SPIN_BEGIN):
        if spin_text.count(needle) != 1:
            raise SystemExit("FAIL %s-controls: %r not once in %s"
                             % (lane, needle, SPIN))
    spin_register = build_kernel(takibi, os.path.join(out, "spin-register"),
                                 spin_text=spin_text.replace(SPIN_TURN,
                                                             SPIN_TURN_T4))
    spin_outside = build_kernel(takibi, os.path.join(out, "spin-outside"),
                                spin_text=spin_text.replace(
                                    SPIN_BEGIN, SPIN_BEGIN_AT_END))
    with open(USER_ENTRY) as f:
        user_entry_text = f.read()
    context_cases = []
    for name, what, needle, plant, expected in CONTEXT_PLANTS:
        if user_entry_text.count(needle) != 1:
            raise SystemExit("FAIL %s-controls: %r not once in %s"
                             % (lane, needle, USER_ENTRY))
        context_cases.append(
            (what, build_kernel(takibi, os.path.join(out, name),
                                user_entry_text=user_entry_text.replace(
                                    needle, plant)),
             expected, MACHINE, SMP))
    context_cases.append(
        ("a restore without its hook",
         build_planted_arch(takibi, lane, out, "context-no-hook",
                            CONTEXT_CHECK, CONTEXT_USE, main_text,
                            CONTEXT_HOOK, ""),
         CONTEXT_FRAME_FAIL, MACHINE, SMP))
    # "extern fn rv_probe_illegal();" is boot.tkb's own declaration.
    decl = "extern fn rv_probe_illegal();\n"
    if main_text.count(decl) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, decl, MAIN))

    def mmu_plant(name, needle, plant):
        text = main_text.replace(needle, plant)
        if "rv_probe_store(" in plant:
            text = text.replace(decl, decl + MMU_PROBE_DECLS.splitlines(True)[0])
        if "rv_probe_jump(" in plant:
            text = text.replace(decl, decl + MMU_PROBE_DECLS.splitlines(True)[1])
        return build_kernel(takibi, os.path.join(out, name), main_text=text)

    mmu_rwx = mmu_plant("mmu-rwx", MMU_ACTIVATE, MMU_PLANT_RWX)
    mmu_asid = mmu_plant("mmu-asid", MMU_ACTIVATE, MMU_PLANT_ASID)
    mmu_asid0 = mmu_plant("mmu-asid0", MMU_ASID0_ACTIVATE, MMU_ASID0_BARE)
    mmu_store = mmu_plant("mmu-store-text", MMU_CHECK, MMU_STORE_TEXT)
    mmu_jump = mmu_plant("mmu-jump-data", MMU_CHECK, MMU_JUMP_DATA)
    mmu_store_evidence = MMU_PASS + UNEXPECTED[len(BOOT):] + \
        exception_evidence_line(mmu_store, "rv_probe_store", 15,
                                "rv_probe_breakpoint_ebreak")
    mmu_jump_evidence = MMU_PASS + UNEXPECTED[len(BOOT):] + \
        exception_evidence_line(mmu_jump, "sv32_root", 12, "sv32_root")
    stacks_unlinked = mmu_plant("stacks-unlinked", STACKS_LINK, "")
    stacks_more = mmu_plant("stacks-more", STACKS_OPEN, STACKS_OPEN_MORE)
    stacks_guard = mmu_plant("stacks-guard", STACKS_GUARD, STACKS_GUARD_STORE)
    stacks_guard_evidence = MMU_PASS + UNEXPECTED[len(BOOT):] + \
        exception_evidence_line(stacks_guard, "rv_probe_store", 15,
                                STACKS_GUARD_VA)
    x9 = build_planted_arch(takibi, lane, out, "frame-pointer-x9",
                            FRAME_POINTER, FRAME_POINTER_USE, main_text,
                            FRAME_POINTER_S0, FRAME_POINTER_X9)
    sepc_next = build_planted_arch(takibi, lane, out, "frame-resume-sepc",
                                   FRAME_RESUME, FRAME_RESUME_USE, main_text,
                                   FRAME_RESUME_SEPC, FRAME_RESUME_SEPC_NEXT)
    window_open = build_kernel(takibi, os.path.join(out, "window-open"),
                               main_text=main_text.replace(WINDOW_READ, WINDOW_OPEN))
    sstatus_next = build_planted_arch(takibi, lane, out,
                                      "frame-resume-sstatus", FRAME_RESUME,
                                      FRAME_RESUME_USE, main_text,
                                      FRAME_RESUME_SSTATUS,
                                      FRAME_RESUME_SSTATUS_WRONG)
    with open(TRAP) as f:
        trap_text = f.read()
    if trap_text.count(TRAP_ACK) != 1 or trap_text.count(TRAP_SERVE) != 1:
        raise SystemExit("FAIL %s-controls: %r or %r not once in %s"
                         % (lane, TRAP_ACK, TRAP_SERVE, TRAP))
    late = trap_text[trap_text.index(TRAP_ACK):
                     trap_text.index(TRAP_SERVE) + len(TRAP_SERVE)]
    stops_plants = [
        ("stops-mask-ignored", TRAP, TRAP_USE, TRAP_MASKED, "false);",
         "a quiescent stop taken while masked", STOPS_MASKED),
        ("stops-late-clear", TRAP, TRAP_USE, late,
         late[len(TRAP_ACK):] + TRAP_ACK,
         "SSIP cleared after the handler has served", STOPS_DEBUG)]
    stops_cases = [
        (what, build_planted_arch(takibi, lane, out, name, source, use,
                                  main_text, needle, plant),
         expected, MACHINE, SMP)
        for name, source, use, needle, plant, what, expected in stops_plants]
    stops_cases.append(
        ("an unmask that does not look at deferred reasons",
         build_kernel(takibi, os.path.join(out, "stops-no-recheck"),
                      main_text=main_text.replace(STOPS_UNMASK_CALL,
                                                  STOPS_UNMASK_BARE)),
         STOPS_UNMASK, MACHINE, SMP))
    event_cases = [
        (what, build_planted_event(takibi, lane, out, name, main_text,
                                   needle, plant), expected, MACHINE, SMP)
        for name, what, needle, plant, expected in EVENT_PLANTS]
    event_cases.append(
        ("a trap return that sets no event",
         build_planted_arch(takibi, lane, out, "event-no-trap", TRAP,
                            TRAP_USE, main_text, TRAP_EVENT, ""),
         EVENT_TRAP, MACHINE, SMP))
    with open(os.path.join(ARCH_BOOT, "entry.S")) as f:
        entry_text = f.read()
    if entry_text.count(START_DTB) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in entry.S"
                         % (lane, START_DTB))
    no_dtb = build_kernel(takibi, os.path.join(out, "no-dtb"),
                          entry_text.replace(START_DTB, ""))
    for name, k, expected, machine, smp in stops_cases + event_cases + context_cases + [
            ("an entry that does not keep the DTB address", no_dtb,
             MEMORY_FAIL, MACHINE, SMP),
            ("a hart that does not pass the ring on", ring_drop, RING_BROKEN,
             MACHINE, SMP),
            ("harts 1-3 that never arm their own timer", no_ticks,
             TIMERS_FAIL, MACHINE, SMP),
            ("a PLIC source never enabled on hart 0", plic_off,
             PLIC_NOT_CLAIMED, MACHINE, SMP),
            ("no timer armed for the spin", spin_no_tick, SPIN_NO_TICK,
             MACHINE, SMP),
            ("a register changed inside the spin", spin_register,
             SPIN_REGISTER, MACHINE, SMP),
            ("a tick outside the spin's bounds", spin_outside, SPIN_OUTSIDE,
             MACHINE, SMP),
            ("no ACLINT SSWI (aclint=off)", kernel, RING_NO_SSWI,
             "virt", SMP),
            ("two harts (-smp 2)", kernel, RING_TWO_HARTS, MACHINE, 2)]:
        bad, _, secs = boot(rom, k, expected, TIMEOUT, machine=machine,
                            smp=smp, aligned=name != NO_RING)
        if bad:
            print("FAIL %s-controls: %s: %s" % (lane, name, bad),
                  file=sys.stderr)
            return 1
        print("%s in %.2fs" % (name, secs))
    for name, r, k, expected, bound, parks in [
            ("double breakpoint prints its FAIL line", rom, twice,
             TRAPS_FAIL, TIMEOUT, False),
            ("a frame pointer read from x9 prints its FAIL line", rom, x9,
             TRAP_S0_FAIL, TIMEOUT, False),
            ("a return address read from sstatus prints its FAIL line", rom,
             sepc_next, TRAP_RETURN_ADDRESS_FAIL, TIMEOUT, False),
            ("a saved state read from s0 prints its FAIL line", rom,
             sstatus_next, TRAP_SAVED_STATE_FAIL, TIMEOUT, False),
            ("a handler with the user-access window open prints its FAIL line",
             rom, window_open, TRAP_WINDOW_FAIL, TIMEOUT, False),
            ("an unhandled S-mode access fault prints the exception "
             "evidence and parks", rom, access_fault, access_fault_evidence,
             TIMEOUT, True),
            ("a writable and executable kernel megapage prints its FAIL "
             "line", rom, mmu_rwx, MMU_WX_FAIL, TIMEOUT, False),
            ("satp with another ASID prints its FAIL line", rom, mmu_asid,
             MMU_SATP_FAIL, TIMEOUT, False),
            ("a satp write without a flush under ASID 0 prints its FAIL "
             "line", rom, mmu_asid0, MMU_ASID0_FAIL, TIMEOUT, False),
            ("an S-mode store to the kernel text faults", rom, mmu_store,
             mmu_store_evidence, TIMEOUT, True),
            ("an S-mode fetch from kernel data faults", rom, mmu_jump,
             mmu_jump_evidence, TIMEOUT, True),
            ("a stack slot with no leaf table prints its FAIL line", rom,
             stacks_unlinked, STACKS_FAIL, TIMEOUT, False),
            ("one stack slot too many prints its FAIL line", rom,
             stacks_more, STACKS_FAIL, TIMEOUT, False),
            ("a store below a mapped stack faults on its guard", rom,
             stacks_guard, stacks_guard_evidence, TIMEOUT, True),
            ("S-mode ecall reaches the ROM's M-mode stop", rom, ecall,
             M_STOP, HANG_TIMEOUT, True),
            # entry.S's own check parks it silently: no fault, no line.
            ("kernel entered in M-mode parks in entry.S", stay_m, kernel,
             b"", HANG_TIMEOUT, True),
            ("user load from a kernel page faults", rom, load_zero,
             LOAD_FAULT, TIMEOUT, False),
            ("user page without U faults on fetch", rom, no_u,
             INSN_FAULT, TIMEOUT, False),
            ("user load fault at a wrong stval is named", rom, load_four,
             STVAL_FAULT, TIMEOUT, False)]:
        bad, _, secs = boot(r, k, expected, bound, parks)
        if bad:
            print("FAIL %s-controls: %s: %s" % (lane, name, bad),
                  file=sys.stderr)
            return 1
        print("%s in %.2fs" % (name, secs))
    cases = [("wrong expected line", rom, kernel, WRONG, TIMEOUT),
             ("hung kernel start", rom, hang, EXPECTED, HANG_TIMEOUT),
             ("double breakpoint", rom, twice, EXPECTED, TIMEOUT),
             ("user load fault at a wrong stval", rom, load_four,
              LOAD_FAULT, TIMEOUT),
             ("kernel asleep in wfi", stay_m, kernel, EXPECTED, HANG_TIMEOUT)]
    for name, r, k, expected, bound in cases:
        bad, _, secs = boot(r, k, expected, bound)
        if bad is None:
            print("FAIL %s-controls: %s was accepted" % (lane, name),
                  file=sys.stderr)
            return 1
        if secs > bound + 2.0:
            print("FAIL %s-controls: %s took %.1fs" % (lane, name, secs),
                  file=sys.stderr)
            return 1
        print("refused %s in %.2fs: %s" % (name, secs, bad))
        if k is hang:
            why = check_hang_dump(bad, hang)
            if why:
                print("FAIL %s-controls: hung kernel start's hart dump: %s"
                      % (lane, why), file=sys.stderr)
                return 1
            print("hung kernel start's hart dump names hart 0 at _start")
        if r is stay_m:
            missing = [w for w in ["qemu threads after "]
                       + ["\nhart %d pc=0x" % h for h in range(SMP)]
                       if w not in bad]
            if missing:
                print("FAIL %s-controls: the sleeping kernel's refusal lacks "
                      "%r:\n%s" % (lane, missing, bad), file=sys.stderr)
                return 1
            print("the sleeping kernel's refusal names every hart's pc")
    report_pass(lane + "-controls", "the passing run is accepted; a double "
                "breakpoint prints its FAIL line, an unhandled S-mode "
                "access fault prints the exception evidence (scause, sepc, "
                "stval) and parks, so do an S-mode store to the kernel "
                "text and a fetch from kernel data, a writable and "
                "executable kernel megapage, a wrong ASID in satp and an "
                "ASID 0 satp write with no flush print "
                "their mmu FAIL lines, a stack slot with no leaf table "
                "and one slot too many print the stacks FAIL line, a store "
                "just below a mapped stack faults, an S-mode ecall prints "
                "the ROM's M-mode stop, a kernel entered in M-mode parks "
                "silently, and a user load from a kernel page and a user "
                "page without U fault at the expected stval, a load at a "
                "wrong stval prints its FAIL line and is refused as a load "
                "fault, a hart that drops the IPI ring, "
                "harts that never arm their own timer, "
                "a spin with no tick, with a tick outside its bounds or "
                "with a changed register, "
                "an unmask that ignores deferred stops, a quiescent stop "
                "taken while masked, SSIP cleared after serving, an entry "
                "that loses the DTB address, a notify that sets no event or "
                "rings no sleeping hart, a wait that clears SSIP or always "
                "sets SIE, a trap return that sets no event, "
                "a kernel context that loses a register, comes back on the "
                "wrong stack or leaves with interrupts open, a restore "
                "without its hook, "
                "aclint=off and -smp 2 print their FAIL lines; a wrong "
                "expected line, a hung kernel "
                "start and the double breakpoint "
                "are refused within their bounds, the hung start's refusal "
                "dumps every hart's registers with hart 0 at _start, and that "
                "of a kernel asleep in wfi keeps the registers; the "
                "image check refuses "
                "SIE set around a flag loop and riscv_wait_for_interrupt "
                "brought back",
                cases=len(cases) + 36)
    return 0


def main_slides(takibi, out, controls):
    from run_riscv32_bare_qemutest import WRONG_LINES, boot_soc
    lane = "riscv32-kernel-soc-slides"
    platform = SOC_PLATFORMS["soc-slides"]
    if os.environ.get("TAKIBI_SLIDES"):
        raise SystemExit("FAIL %s: runs on the test slides; unset "
                         "TAKIBI_SLIDES" % lane)
    expected = slides_expected(slides.test_deck())
    typed = "".join(keys + "\\r" for keys, _ in SLIDES_TYPED)

    def sim(image, want, stop=None):
        return boot_soc(image, want, SLIDES_TIMEOUT, fb=True,
                        max_cycles=platform["cycles"], typed=typed, stop=stop)

    kernel = build_kernel(takibi, os.path.join(out, "kernel"),
                          platform=platform)
    bad, text, secs = sim(kernel, expected)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (lane, bad), file=sys.stderr)
        return 1
    print("passed in %.2fs (simulator log %s.sim.log)" % (secs, kernel))
    if not controls:
        report_pass(lane, "the kernel harness drew three slides, changed them "
                    "by typed keys, and read back from the framebuffer what "
                    "the slide file holds, in lockstep, in %.2fs" % secs,
                    boots=1)
        return 0
    with open(platform["main"]) as f:
        main_text = f.read()

    def planted(name, needle, path):
        """The root with `needle`'s path replaced, built."""
        if main_text.count(needle) != 1:
            raise SystemExit("FAIL %s-controls: %r not once in %s"
                             % (lane, needle, platform["main"]))
        rel = os.path.relpath(path, ROOT).replace(os.sep, "/")
        text = main_text.replace(needle, re.sub('".*"', '"%s"' % rel, needle))
        return build_kernel(takibi, os.path.join(out, name), main_text=text,
                            platform=platform)

    embed = 'embed_file("kernel/build/slides/deck.tks")'
    good = slides.pack_deck(slides.test_deck())
    small = slides.Shape(320, 240, 4)
    files = [
        ("magic", b"X" + good[1:], b"slides: wrong magic\n"),
        ("short", good[:-1], b"slides: file too short\n"),
        ("shape", slides.pack_deck(slides.Deck(small, [slides.slide(
            [[0] * 320] * 240, "small", shape=small)])),
         b"slides: the framebuffer has another shape\n")]
    for name, data, line in files:
        path = os.path.join(out, name + ".tks")
        slides.write_file(path, data)
        bad, _, secs = sim(planted(name, embed, path), TRAPS_PASS + line)
        if bad:
            print("FAIL %s-controls: %s: %s" % (lane, name, bad),
                  file=sys.stderr)
            return 1
        print("a wrong slide file (%s) prints %r in %.2fs"
              % (name, line.decode().rstrip(), secs))
    # A viewer that draws every line two pixels to the left: the sums differ.
    view = os.path.join(ROOT, "kernel", "drivers", "video", "slide_view.tkb")
    with open(view) as f:
        view_text = f.read()
    draw = "fb_put_line(y, file, start);"
    if view_text.count(draw) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, draw, view))
    path = os.path.join(out, "moved_view.tkb")
    with open(path, "w") as f:
        f.write(view_text.replace(draw, "fb_put_line(y, file, start + 1);"))
    moved = planted("moved", 'use "kernel/drivers/video/slide_view.tkb"', path)
    # Both runs end at slide 1's line, which is known for the moved picture
    # too. Only the comparison of lines counts as a refusal: a run that hangs
    # or times out has not shown what the control is about.
    shape, (palette, body) = slides.STAGE1, slides.test_deck().slides[0]
    start = slides.HEADER_BYTES + shape.slide_bytes - len(body) + 1
    line = "slide 1/%d draw 1 sum %%08x\n" % len(slides.test_deck().slides)
    right, left = ((line % slides.shown_sum(shape, (palette, pixels))).encode()
                   for pixels in (body, good[start:start + len(body)]))
    wrong = right[:-2] + (b"0" if right[-2:-1] != b"0" else b"1") + b"\n"
    for what, image, want, stop in [
            ("a picture drawn two pixels to the left", moved, right, left),
            ("a wrong expected sum", kernel, wrong, right)]:
        bad, _, secs = sim(image, TRAPS_PASS + want, stop)
        if bad is None or not bad.startswith(WRONG_LINES):
            print("FAIL %s-controls: %s: %s" % (lane, what, bad or "accepted"),
                  file=sys.stderr)
            return 1
        print("refused %s in %.2fs: %s" % (what, secs, bad))
    report_pass(lane + "-controls", "the passing run is accepted; a slide "
                "file with a wrong magic, a missing byte or another shape is "
                "refused by name; a picture drawn two pixels to the left and "
                "a wrong expected sum are refused", cases=len(files) + 2)
    return 0


def main_soc(takibi, out, name, controls):
    if SOC_PLATFORMS[name].get("slides"):
        return main_slides(takibi, out, controls)
    from run_riscv32_bare_qemutest import (
        OUT_OF_CYCLES, WRONG_LINES, boot_soc, plant_fb_mutant)
    lane = "riscv32-kernel-" + name
    platform = SOC_PLATFORMS[name]
    expected = platform["expected"]

    def sim(image, want, cycles=platform["cycles"]):
        return boot_soc(image, want, SOC_TIMEOUT, fb=platform["fb"],
                        max_cycles=cycles)

    kernel = build_kernel(takibi, os.path.join(out, "kernel"),
                          platform=platform)
    bad, text, secs = sim(kernel, expected)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (lane, bad), file=sys.stderr)
        return 1
    print("passed in %.2fs (simulator log %s.sim.log)" % (secs, kernel))
    if not controls:
        report_pass(lane, "the SoC's boot ROM entered the kernel in S-mode; "
                    "a breakpoint, an illegal instruction and a timer "
                    "interrupt went through the generated sret path; "
                    + ("the framebuffer driver drew and read back its "
                       "picture and saw two frames; " if platform["fb"] else "")
                    + "a user program ran under Sv32 and exited, in "
                    "lockstep, in %.2fs" % secs, boots=1)
        return 0
    hang = build_kernel(takibi, os.path.join(out, "hang"), HANG_START,
                        platform=platform)
    cases = [("wrong expected line", kernel,
              expected.replace(b"entry", b"entrY"), platform["cycles"],
              WRONG_LINES),
             ("hung kernel start", hang, expected, SOC_HANG_CYCLES,
              OUT_OF_CYCLES)]
    for what, image, want, cycles, refusal in cases:
        bad, _, secs = sim(image, want, cycles)
        if bad is None or not bad.startswith(refusal):
            print("FAIL %s-controls: %s: %s" % (lane, what, bad or "accepted"),
                  file=sys.stderr)
            return 1
        print("refused %s in %.2fs: %s" % (what, secs, bad))
    # GitHub issue #1928: an unhandled S-mode trap on the SoC prints the
    # unexpected-trap line and the riscv exception evidence, and parks.
    with open(PROBES) as f:
        probes_text = f.read()
    if probes_text.count(PROBE_ILLEGAL) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, PROBE_ILLEGAL, PROBES))
    misaligned_dir = os.path.join(out, "misaligned")
    misaligned = build_kernel(takibi, misaligned_dir, platform=platform,
                              probes_text=probes_text.replace(
                                  PROBE_ILLEGAL, PROBE_LOAD_MISALIGNED))
    evidence = UNEXPECTED + exception_evidence_line(
        os.path.join(misaligned_dir, "kernel.elf"), "rv_probe_illegal", 4, 2)
    bad, _, secs = sim(misaligned, evidence, SOC_HANG_CYCLES)
    if bad:
        print("FAIL %s-controls: an unhandled S-mode misaligned load: %s"
              % (lane, bad), file=sys.stderr)
        return 1
    print("an unhandled S-mode misaligned load prints the exception "
          "evidence in %.2fs" % secs)
    shown = 1
    if platform["fb"]:
        # The driver built for the next contract version: the kernel must
        # print the attach failure and stop before the user program.
        with open(platform["main"]) as f:
            main_text = f.read()
        driver_use = 'use "kernel/drivers/video/fb.tkb";'
        if main_text.count(driver_use) != 1:
            raise SystemExit("FAIL %s-controls: %r not once in %s"
                             % (lane, driver_use, platform["main"]))
        mutant_dir = os.path.join(out, "id-mutant")
        plant_fb_mutant(mutant_dir)
        mutant_use = 'use "%s";' % os.path.relpath(
            os.path.join(mutant_dir, "fb.tkb"), ROOT).replace(os.sep, "/")
        mutant = build_kernel(takibi, mutant_dir,
                              main_text=main_text.replace(driver_use, mutant_use),
                              platform=platform)
        bad, _, secs = sim(mutant, TRAPS_PASS + b"fb: wrong id 54464201\n",
                           SOC_HANG_CYCLES * 4)
        if bad:
            print("FAIL %s-controls: a driver for the next contract version: %s"
                  % (lane, bad), file=sys.stderr)
            return 1
        print("a driver for the next contract version stops at attach in %.2fs"
              % secs)
        shown += 1
    report_pass(lane + "-controls", "the passing run is accepted; a wrong "
                "expected line and a hung kernel start are refused; an "
                "unhandled S-mode misaligned load prints the exception "
                "evidence (scause, sepc, stval) and parks"
                + ("; a driver for the next contract version prints its "
                   "attach failure" if platform["fb"] else ""),
                cases=len(cases) + shown)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
