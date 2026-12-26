/* SPDX-License-Identifier: MIT
 *
 * GitHub issues #638 stage 8, #1841: the spin a real S-mode preemption
 * interrupts, the riscv32 counterpart of el1_preempt_spin_asm in
 * kernel/arch/arm64/kernel/user_entry.S, under the same names.
 *
 * Current limitations (2026-12-22):
 * - No riscv kernel switches on a tick yet. riscv32-kernel-qemu takes one
 *   timer interrupt inside the loop and returns to it; the scenario that
 *   switches (kernel/kernel/el1_preempt_scenario.tkb) only type-checks.
 * - gp and tp are not checked: tp is the hart's own and gp is unused.
 * - RV32IMA has no floating-point state to check.
 */

    .section .text, "ax"

/* el1_preempt_spin_asm(rounds) -> 1 when every register it filled still holds
 * its pattern after `rounds` (at least 1) turns of the loop, 0 otherwise.
 * The caller-saved registers are used on purpose: only a trap frame brings
 * those back. a0 is the count, s1 keeps sp, and s0 stays the caller's frame
 * pointer, so a frame walk from inside the loop still works; both are
 * checked too. A leaf, though ra holds a pattern during the loop. */
    .balign 4
    .globl el1_preempt_spin_asm
    .type el1_preempt_spin_asm, @function
el1_preempt_spin_asm:
    addi  sp, sp, -64
    sw    ra, 0(sp)
    sw    s0, 4(sp)
    sw    s1, 8(sp)
    sw    s2, 12(sp)
    sw    s3, 16(sp)
    sw    s4, 20(sp)
    sw    s5, 24(sp)
    sw    s6, 28(sp)
    sw    s7, 32(sp)
    sw    s8, 36(sp)
    sw    s9, 40(sp)
    sw    s10, 44(sp)
    sw    s11, 48(sp)
    mv    s1, sp
    li    a1, 0x638
    li    a2, 0x639
    li    a3, 0x63a
    li    a4, 0x63b
    li    a5, 0x63c
    li    a6, 0x63d
    li    a7, 0x63e
    li    t0, 0x63f
    li    t1, 0x640
    li    t2, 0x641
    li    t3, 0x642
    li    t4, 0x643
    li    t5, 0x644
    li    t6, 0x645
    li    s2, 0x646
    li    s3, 0x647
    li    s4, 0x648
    li    s5, 0x649
    li    s6, 0x64a
    li    s7, 0x64b
    li    s8, 0x64c
    li    s9, 0x64d
    li    s10, 0x64e
    li    s11, 0x64f
    li    ra, 0x650
el1_preempt_spin_begin:
    addi  a0, a0, -1
    bnez  a0, el1_preempt_spin_begin
el1_preempt_spin_end:
    /* a0 is 0 here, the result of every early exit. t0 first: the other
     * checks use it. */
    addi  t0, t0, -0x63f
    bnez  t0, .Lel1_preempt_spin_done
    bne   s1, sp, .Lel1_preempt_spin_done
    lw    t0, 4(sp)
    bne   s0, t0, .Lel1_preempt_spin_done
    li    t0, 0x638
    bne   a1, t0, .Lel1_preempt_spin_done
    li    t0, 0x639
    bne   a2, t0, .Lel1_preempt_spin_done
    li    t0, 0x63a
    bne   a3, t0, .Lel1_preempt_spin_done
    li    t0, 0x63b
    bne   a4, t0, .Lel1_preempt_spin_done
    li    t0, 0x63c
    bne   a5, t0, .Lel1_preempt_spin_done
    li    t0, 0x63d
    bne   a6, t0, .Lel1_preempt_spin_done
    li    t0, 0x63e
    bne   a7, t0, .Lel1_preempt_spin_done
    li    t0, 0x640
    bne   t1, t0, .Lel1_preempt_spin_done
    li    t0, 0x641
    bne   t2, t0, .Lel1_preempt_spin_done
    li    t0, 0x642
    bne   t3, t0, .Lel1_preempt_spin_done
    li    t0, 0x643
    bne   t4, t0, .Lel1_preempt_spin_done
    li    t0, 0x644
    bne   t5, t0, .Lel1_preempt_spin_done
    li    t0, 0x645
    bne   t6, t0, .Lel1_preempt_spin_done
    li    t0, 0x646
    bne   s2, t0, .Lel1_preempt_spin_done
    li    t0, 0x647
    bne   s3, t0, .Lel1_preempt_spin_done
    li    t0, 0x648
    bne   s4, t0, .Lel1_preempt_spin_done
    li    t0, 0x649
    bne   s5, t0, .Lel1_preempt_spin_done
    li    t0, 0x64a
    bne   s6, t0, .Lel1_preempt_spin_done
    li    t0, 0x64b
    bne   s7, t0, .Lel1_preempt_spin_done
    li    t0, 0x64c
    bne   s8, t0, .Lel1_preempt_spin_done
    li    t0, 0x64d
    bne   s9, t0, .Lel1_preempt_spin_done
    li    t0, 0x64e
    bne   s10, t0, .Lel1_preempt_spin_done
    li    t0, 0x64f
    bne   s11, t0, .Lel1_preempt_spin_done
    li    t0, 0x650
    bne   ra, t0, .Lel1_preempt_spin_done
    li    a0, 1
.Lel1_preempt_spin_done:
    lw    ra, 0(sp)
    lw    s0, 4(sp)
    lw    s1, 8(sp)
    lw    s2, 12(sp)
    lw    s3, 16(sp)
    lw    s4, 20(sp)
    lw    s5, 24(sp)
    lw    s6, 28(sp)
    lw    s7, 32(sp)
    lw    s8, 36(sp)
    lw    s9, 40(sp)
    lw    s10, 44(sp)
    lw    s11, 48(sp)
    addi  sp, sp, 64
    ret
    .size el1_preempt_spin_asm, . - el1_preempt_spin_asm

/* The loop's bounds: a tick whose sepc is in [begin, end) interrupted the
 * filled registers. */
    .balign 4
    .globl el1_preempt_spin_begin_address_asm
    .type el1_preempt_spin_begin_address_asm, @function
el1_preempt_spin_begin_address_asm:
    la    a0, el1_preempt_spin_begin
    ret
    .size el1_preempt_spin_begin_address_asm, . - el1_preempt_spin_begin_address_asm

    .balign 4
    .globl el1_preempt_spin_end_address_asm
    .type el1_preempt_spin_end_address_asm, @function
el1_preempt_spin_end_address_asm:
    la    a0, el1_preempt_spin_end
    ret
    .size el1_preempt_spin_end_address_asm, . - el1_preempt_spin_end_address_asm
