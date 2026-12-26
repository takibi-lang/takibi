/* GitHub issue #1841 slice 2: the riscv32 helpers that
 * kernel/arch/riscv/kernel/cpu_stop_extern.tkb declares for
 * kernel/kernel/cpu_authority.tkb. Leaves: each returns to its caller,
 * except kernel_invariant_stop_asm, which does not return. */
    .section .text

/* kernel_cpu_offset() -> this hart's index times the per-core stack group
 * stride. That is what tp holds in S (#2511; entry.S sets it, the generated
 * trap entry reloads it on a trap from U), as TPIDR_EL1 does on arm64. */
    .global kernel_cpu_offset
    .type kernel_cpu_offset, %function
kernel_cpu_offset:
    mv      a0, tp
    ret
    .size kernel_cpu_offset, . - kernel_cpu_offset

/* GitHub issue #638: the preempt count of the stack sp stands on, the word
 * 16 bytes below the top of its 0x8000-aligned run, as on arm64:
 * (sp | 0x7fff) - 15. Only the task on that stack writes it.
 * preempt_count_add(delta) -> the count before the add. */
    .global preempt_count_add
    .type preempt_count_add, %function
preempt_count_add:
    li      t1, 0x7fff
    or      t0, sp, t1
    lw      t2, -15(t0)
    add     t3, t2, a0
    sw      t3, -15(t0)
    mv      a0, t2
    ret
    .size preempt_count_add, . - preempt_count_add

    .global preempt_count_at
    .type preempt_count_at, %function
preempt_count_at:
    li      t1, 0x7fff
    or      t0, a0, t1
    lw      a0, -15(t0)
    ret
    .size preempt_count_at, . - preempt_count_at

    .global preempt_count_reset
    .type preempt_count_reset, %function
preempt_count_reset:
    li      t1, 0x7fff
    or      t0, sp, t1
    sw      zero, -15(t0)
    ret
    .size preempt_count_reset, . - preempt_count_reset

/* GitHub issue #1844 slice 3: kernel_invariant_stop_asm masks interrupts and
 * branches into kernel_invariant_evidence
 * (kernel/arch/riscv/kernel/exception_evidence.tkb) with origin 1, no
 * frame and the caller's return address, as arm64's user_entry.S does. */
    .global kernel_invariant_stop_asm
    .type kernel_invariant_stop_asm, %function
kernel_invariant_stop_asm:
    li      t0, 0x2
    csrc    sstatus, t0
    mv      a2, ra
    li      a1, 0
    li      a0, 1
    j       kernel_invariant_evidence
    .size kernel_invariant_stop_asm, . - kernel_invariant_stop_asm
