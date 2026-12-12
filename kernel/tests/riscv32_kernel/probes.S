/* GitHub issue #1671: the two synchronous traps the riscv32 harness takes
 * on purpose. Each is a leaf called from Takibi: it executes one 4-byte
 * trapping instruction, the trap path steps sepc over it, and it returns.
 * In S-mode, reading mhartid is an illegal instruction (scause 2), and
 * ebreak is a breakpoint (scause 3); the boot ROM delegates both to S. */
    .section .text, "ax"
    .balign 4
    .globl rv_probe_breakpoint
rv_probe_breakpoint:
    .option push
    .option norvc
    ebreak
    .option pop
    ret

    .balign 4
    .globl rv_probe_illegal
rv_probe_illegal:
    csrr  t0, mhartid
    ret
