/* GitHub issue #1671: the riscv32 kernel's S-mode entry on QEMU virt.
 * The boot ROM (takibi-hardware#37's, or the temporary stand-in under
 * kernel/tests/riscv32_kernel/rom/) mrets here in S-mode with a0 = hartid
 * and a1 = the DTB address (maintainer decision D58), on every hart at
 * once. Hart 0 clears .bss and calls main. Harts 1-3 (#1671 slice d) wait
 * with sie.SSIE set until hart 0's first ACLINT SSWI IPI sets sip.SSIP,
 * clear it, and call secondary_main(hartid) on their own stack; they touch
 * no memory before that, so hart 0's .bss clear cannot race them. A hartid
 * of 4 or more parks.
 *
 * Before Takibi runs, the entry proves it is in S-mode and that the ROM
 * delegated illegal instructions: it points stvec at s_mode_ok and reads
 * mhartid. In S-mode that read is an illegal instruction taken through
 * stvec; in M-mode it succeeds, falls through, and the hart parks without
 * printing (the runner's timeout reports it). No trap frame is saved:
 * s_mode_ok never returns to the faulting instruction. It then points
 * stvec at riscv_trap_entry, which kernel/arch/riscv/kernel/trap.tkb
 * declares and the compiler generates (exception_entry). */
    /* csr_bits.tkb's RISCV_HART_OFFSET_SHIFT. A link script that lays out
     * per-core stacks asserts that their stride is riscv_hart_offset_stride. */
    .equ HART_OFFSET_SHIFT, 16
    .globl riscv_hart_offset_stride
    .equ riscv_hart_offset_stride, 1 << HART_OFFSET_SHIFT
    .section .text.boot, "ax"
    .globl _start
_start:
    li    t0, 4
    bgeu  a0, t0, park          /* past the harness's four harts */
    mv    s0, a0
    /* In S tp is this hart's byte offset between the per-core stack groups
     * (#1675, #2511), as TPIDR_EL1 is on arm64: riscv_hart_id(),
     * kernel_cpu_offset() and the generated trap entry depend on it. */
    slli  tp, a0, HART_OFFSET_SHIFT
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
    /* sscratch is 0 while in S: the trap entry swap convention. */
    csrw  sscratch, zero
    bnez  s0, secondary
    la    t0, __bss_start
    la    t1, __bss_end
1:  bgeu  t0, t1, 2f
    sw    zero, 0(t0)
    addi  t0, t0, 4
    j     1b
2:  la    t0, boot_dtb_address  /* after the clear: it is in .bss */
    sw    s1, 0(t0)
    /* GitHub issues #638, #2514: zero the preempt word of every static
     * stack, 16 bytes below the end of its 0x8000-aligned run, before
     * anything stands on one. RAM is not 0 at power-on. The runs are
     * contiguous (kernel/kernel/stack_symbols.tkb), so this covers the
     * secondary harts' too; a kernel whose stacks have no runs defines an
     * empty block. */
    la    t0, boot_stack_run_bottom
    la    t1, percpu_stack_end
    li    t2, 0x8000
4:  bgeu  t0, t1, 5f
    add   t0, t0, t2
    sw    zero, -16(t0)
    j     4b
5:
    la    sp, stack_top
    mv    a0, s0
    mv    a1, s1
    call  main

    /* Hart s0 (1-3): wait for the release IPI, then its own 4 KiB stack,
     * top at secondary_stacks + s0 * 4096, above hart 0's stack. */
secondary:
    csrsi sie, 2                /* SSIE: wfi wakes on sip.SSIP */
3:  wfi
    csrr  t0, sip
    andi  t0, t0, 2
    beqz  t0, 3b
    csrci sip, 2
    la    sp, secondary_stacks
    slli  t0, s0, 12
    add   sp, sp, t0
    fence
    mv    a0, s0
    call  secondary_main

    .balign 4
park:
    wfi
    j     park

    /* kernel/arch/riscv/boot/boot_extern.tkb: the ROM's a1. */
    .globl boot_dtb_address_read_asm
    .type boot_dtb_address_read_asm, @function
boot_dtb_address_read_asm:
    la    a0, boot_dtb_address
    lw    a0, 0(a0)
    ret

    .section .bss.boot, "aw", @nobits
    .balign 4
boot_dtb_address:
    .skip 4
