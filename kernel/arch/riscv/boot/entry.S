/* GitHub issue #1671: the riscv32 kernel's S-mode entry on QEMU virt.
 * The boot ROM (takibi-hardware#37's, or the temporary stand-in under
 * kernel/tests/riscv32_kernel/rom/) mrets here in S-mode with a0 = hartid
 * and a1 = the DTB address (maintainer decision D58). Only hart 0 goes on;
 * the others park until SMP bring-up through ACLINT SSWI.
 *
 * Before Takibi runs, the entry proves it is in S-mode and that the ROM
 * delegated illegal instructions: it points stvec at s_mode_ok and reads
 * mhartid. In S-mode that read is an illegal instruction taken through
 * stvec; in M-mode it succeeds, falls through, and the hart parks without
 * printing (the runner's timeout reports it). No trap frame is saved:
 * s_mode_ok never returns to the faulting instruction. It then points
 * stvec at riscv_trap_entry, which kernel/arch/riscv/kernel/trap.tkb
 * declares and the compiler generates (exception_entry). */
    .section .text.boot, "ax"
    .globl _start
_start:
    bnez  a0, park
    mv    s0, a0
    mv    s1, a1
    la    t0, s_mode_ok
    csrw  stvec, t0
    csrr  t0, mhartid
    j     park                  /* not S-mode: the read did not trap */

    .balign 4
s_mode_ok:
    la    t0, riscv_trap_entry  /* the compiler-generated trap entry */
    csrw  stvec, t0
    li    t0, 2                 /* scause 2: illegal instruction */
    csrr  t1, scause
    bne   t0, t1, park
    la    t0, __bss_start
    la    t1, __bss_end
1:  bgeu  t0, t1, 2f
    sw    zero, 0(t0)
    addi  t0, t0, 4
    j     1b
    /* sscratch is 0 while in S: the trap entry swap convention. */
2:  csrw  sscratch, zero
    la    sp, stack_top
    mv    a0, s0
    mv    a1, s1
    call  main

    .balign 4
park:
    wfi
    j     park
