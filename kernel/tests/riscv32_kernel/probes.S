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

/* GitHub issue #1863: the caller's frame pointer. A leaf with no frame of
 * its own, so s0 is still the calling Takibi function's (its CFA under
 * frame-pointer=all), for boot.tkb's frame-record check. */
    .balign 4
    .globl rv_frame_pointer
rv_frame_pointer:
    mv    a0, s0
    ret
