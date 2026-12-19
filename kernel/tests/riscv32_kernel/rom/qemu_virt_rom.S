/* TEMPORARY (GitHub issue #1671, maintainer decision D58): a QEMU-only
 * stand-in for takibi-hardware#37's reduced boot ROM. Delete this file and
 * rom.ld when hardware.lock pins a takibi-hardware commit that builds that
 * ROM for QEMU virt; the riscv32-kernel-qemu runner then loads the pinned
 * ROM through -bios instead.
 *
 * The contract it follows (D58): no resident M-mode service. On every hart
 * it delegates every exception except ecalls from S and M, delegates the
 * S-level interrupts (SSIP, STIP, SEIP), lets S and U read cycle, time and
 * instret, enables Sstc (menvcfgh.STCE) and the Zicbom CBOs (menvcfg.CBIE,
 * CBCFE), opens PMP to all of memory, and
 * mrets to the kernel at KERNEL_ENTRY in S-mode with a0 = hartid and
 * a1 = the DTB address. IPIs are ACLINT SSWI and remote fences are IPI plus
 * a local sfence.vma, so this ROM answers no SBI call: any trap into M-mode
 * after the mret is a bug, printed as "!M" and the mcause in hex on the
 * UART, and the hart stops.
 *
 * QEMU virt's reset stub enters here (the -bios image at 0x80000000) with
 * a0 = mhartid and a1 = the DTB address; both pass through unchanged. */
    .equ UART_BASE, 0x10000000
    .equ KERNEL_ENTRY, 0x80200000
    .section .text.boot, "ax"
    .globl _start
_start:
    la    t0, m_trap
    csrw  mtvec, t0
    li    t0, 0xf1ff            /* exceptions 0-15 except 9, 10, 11 (ecalls from S, reserved, M) */
    csrw  medeleg, t0
    li    t0, 0x222             /* SSIP, STIP, SEIP */
    csrw  mideleg, t0
    li    t0, 7                 /* cycle, time, instret */
    csrw  mcounteren, t0
    li    t0, 0x80000000        /* menvcfgh.STCE: Sstc for S-mode */
    csrw  0x31a, t0
    li    t0, 0x70              /* menvcfg CBIE = 11 (inval), CBCFE: Zicbom for S-mode (#1867) */
    csrw  0x30a, t0
    li    t0, -1                /* pmpaddr0 all ones, NAPOT: all memory */
    csrw  pmpaddr0, t0
    li    t0, 0x1f              /* R W X, A = NAPOT */
    csrw  pmpcfg0, t0
    csrw  mie, zero
    li    t0, KERNEL_ENTRY
    csrw  mepc, t0
    li    t0, 0x1880            /* clear MPP and MPIE */
    csrc  mstatus, t0
    li    t0, 0x800             /* MPP = S */
    csrs  mstatus, t0
    mret

    .balign 4
m_trap:
    li    t0, UART_BASE
    li    t1, 0x21              /* '!' */
    sb    t1, 0(t0)
    li    t1, 0x4d              /* 'M' */
    sb    t1, 0(t0)
    csrr  t2, mcause
    li    t3, 28
1:  srl   t1, t2, t3
    andi  t1, t1, 0xf
    addi  t1, t1, 0x30
    li    t4, 0x39
    ble   t1, t4, 2f
    addi  t1, t1, 0x27          /* past '9' to 'a' */
2:  sb    t1, 0(t0)
    addi  t3, t3, -4
    bgez  t3, 1b
    li    t1, 0x0a
    sb    t1, 0(t0)
3:  wfi
    j     3b
