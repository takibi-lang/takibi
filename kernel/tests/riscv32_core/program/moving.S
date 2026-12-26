/* GitHub issue #2495: a static position-independent riscv32 program, the other
 * kind that the kernel loads, beside first.tkb's. It reaches its data from pc,
 * prints a line, counts its word up in memory and leaves with it. */
    .section .text, "ax"
    .global _start
    .type _start, %function
_start:
    li      a7, 64              /* write(1, line, its length) */
    li      a0, 1
    lla     a1, line
    li      a2, line_end - line
    ecall
    lla     a1, count
    lw      a0, 0(a1)
    addi    a0, a0, 1
    sw      a0, 0(a1)
    lw      a0, 0(a1)
    li      a7, 94              /* exit_group */
    ecall
    .size _start, . - _start

    .section .rodata, "a"
line:       .ascii "moving: up\n"
line_end:

    .data
    .balign 4
count:      .word 20
