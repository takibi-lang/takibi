/* GitHub issue #1553: reset entry for the bare-metal riscv32 programs in
 * this directory. QEMU virt with -bios none starts every hart at the RAM
 * base; only hart 0 runs, the rest park. The stack is link.ld's. */
    .section .text.boot, "ax"
    .globl _start
_start:
    csrr    t0, mhartid
    bnez    t0, park
    la      sp, stack_top
    call    main
park:
    wfi
    j       park
