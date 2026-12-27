/* GitHub issue #1671: the two synchronous traps the riscv32 harness takes
 * on purpose. Each is a leaf called from Takibi: it executes one 4-byte
 * trapping instruction, the trap path steps sepc over it, and it returns.
 * In S-mode, reading mhartid is an illegal instruction (scause 2), and
 * ebreak is a breakpoint (scause 3); the boot ROM delegates both to S. */
    .section .text, "ax"
    .balign 4
    .globl rv_probe_breakpoint
rv_probe_breakpoint:
    /* GitHub issue #1892: s0 holds a known value at the ebreak, so the
     * trap frame's saved s0 can be checked against it (boot.tkb's
     * riscv_trap_breakpoint_frame). s0 is callee-saved: kept on the
     * stack around the ebreak.
     * GitHub issue #1894: sstatus.SUM is set across the ebreak, so the
     * frame's saved sstatus holds a bit only this probe sets, and the
     * frame's sepc must be rv_probe_breakpoint_ebreak. */
    addi  sp, sp, -16
    sw    s0, 12(sp)
    li    s0, 0x5eed5000
    li    t0, 0x40000
    csrs  sstatus, t0
    .option push
    .option norvc
    .globl rv_probe_breakpoint_ebreak
rv_probe_breakpoint_ebreak:
    ebreak
    .option pop
    li    t0, 0x40000
    csrc  sstatus, t0
    lw    s0, 12(sp)
    addi  sp, sp, 16
    ret

/* GitHub issue #1894: the breakpoint probe's ebreak address, the sepc its
 * trap frame must hold. */
    .balign 4
    .globl rv_probe_breakpoint_address_asm
rv_probe_breakpoint_address_asm:
    la    a0, rv_probe_breakpoint_ebreak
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
    .globl rv_frame_pointer_asm
rv_frame_pointer_asm:
    mv    a0, s0
    ret

/* GitHub issue #1841 slice 15: one S-mode store to, and one jump to, the
 * address in a0, for the runner's W^X controls. The kernel text takes no
 * store (scause 15, sepc here) and kernel data no fetch (scause 12, sepc
 * the address); the passing kernel calls neither. */
    .balign 4
    .globl rv_probe_store
rv_probe_store:
    sw    zero, 0(a0)
    ret

    .balign 4
    .globl rv_probe_load
rv_probe_load:
    lw    a0, 0(a0)
    ret

    .balign 4
    .globl rv_probe_jump
rv_probe_jump:
    jr    a0
