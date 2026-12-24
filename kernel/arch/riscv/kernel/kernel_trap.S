/* GitHub issue #1844 slice 27: riscv_trap_frame_entry's dispatch, called with the
 * saved frame's address in a0 and interrupts masked. It goes on to one of the
 * two roots of kernel_trap.tkb, which return the frame to resume.
 *
 * AArch64 has a vector slot for each kind of trap. The takibi-hardware core's
 * stvec is direct mode only, so one entry takes both, and they are parted
 * here, before any Takibi code runs: an interrupt handler must not block, and
 * a syscall may. scause's top bit is set for an interrupt. */
    .section .text, "ax"

/* GitHub issue #2501: where entry.S points stvec, in front of the generated
 * entry, which stores its frame through sp at once. With sp in a stack's guard
 * page that store faults, and the entry would enter itself, one frame lower
 * each time, until sp has left the guard page. Every kernel stack is the upper
 * half of a 0x8000-aligned run (kernel/kernel/process.tkb), so bit 14 of sp is
 * set on a stack and clear below one. A trap from S with the bit clear moves to
 * this hart's overflow stack and reports. Until then sscratch is the only spare
 * register and no memory is touched. A second trap during the report finds the
 * bit set and takes the ordinary path.
 *
 * A frame that does not fit under a good sp goes into the 12 KiB between the
 * guard and the stack, which are reserved and mapped.
 *
 * The compiler has this test for AArch64 (exception_entry's stack_guard
 * keys), not for riscv32. */
    .equ KERNEL_STACK_SHIFT, 14         /* process.tkb */
    .equ PERCPU_STACK_GROUP_SHIFT, 16   /* cpu_authority.tkb */
    .balign 4
    .global riscv_trap_entry
    .type riscv_trap_entry, %function
riscv_trap_entry:
    csrrw   sp, sscratch, sp
    bnez    sp, 1f                      /* from U: this is the stack's top */
    csrr    sp, sscratch
    slli    sp, sp, 31 - KERNEL_STACK_SHIFT
    bgez    sp, 2f
    li      sp, 0
1:  csrrw   sp, sscratch, sp
    j       riscv_trap_frame_entry
    /* a0 = the bad sp. Nothing resumes it. */
2:  csrrw   a0, sscratch, zero
    slli    t0, tp, PERCPU_STACK_GROUP_SHIFT
    lla     sp, overflow_stack_top
    add     sp, sp, t0
    sw      zero, 0(sp)                 /* the stack's preempt word */
    mv      s0, zero
    call    riscv_stack_overflow
3:  j       3b
    .size riscv_trap_entry, . - riscv_trap_entry

    .global riscv_trap_split
    .type riscv_trap_split, %function
riscv_trap_split:
    csrr    t0, scause
    bltz    t0, 1f
    tail    riscv_trap_exception
1:  tail    riscv_trap_interrupt
    .size riscv_trap_split, . - riscv_trap_split
