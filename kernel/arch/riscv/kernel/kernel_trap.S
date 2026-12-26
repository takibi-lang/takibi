/* GitHub issue #1844 slice 27: riscv_trap_entry's dispatch, called with the
 * saved frame's address in a0 and interrupts masked. It goes on to one of the
 * two roots of kernel_trap.tkb or trap.tkb, which return the frame to resume.
 *
 * AArch64 has a vector slot for each kind of trap. The takibi-hardware core's
 * stvec is direct mode only, so one entry takes both, and they are parted
 * here, before any Takibi code runs: an interrupt handler must not block, and
 * a syscall may. scause's top bit is set for an interrupt. */
    .section .text, "ax"

    .global riscv_trap_split
    .type riscv_trap_split, %function
riscv_trap_split:
    csrr    t0, scause
    bltz    t0, 1f
    tail    riscv_trap_exception
1:  tail    riscv_trap_interrupt
    .size riscv_trap_split, . - riscv_trap_split
