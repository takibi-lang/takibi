/* GitHub issue #1841 slice 2: the riscv32 helpers that
 * kernel/arch/riscv/kernel/cpu_stop_extern.tkb declares for
 * kernel/kernel/cpu_authority.tkb. Leaves: each returns to its caller,
 * except kernel_invariant_stop, which does not return. */
    .section .text

/* kernel_cpu_offset() -> this hart's index times the per-core stack group
 * stride, 1 << PERCPU_STACK_GROUP_SHIFT (16, cpu_authority.tkb). tp is the
 * hart id in S (#1675; entry.S sets it, the generated trap entry reloads it
 * on a trap from U), so no per-CPU register is needed (#1841 D3 (b)). */
    .global kernel_cpu_offset
    .type kernel_cpu_offset, %function
kernel_cpu_offset:
    slli    a0, tp, 16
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

/* riscv stub: #1844 -- kernel_invariant_stop masks interrupts and parks in
 * wfi with no evidence report. arm64's branches into
 * kernel_invariant_evidence (exception_evidence.tkb), which #1844 splits;
 * #1844 replaces this stub. Coordinator decision on #1841 (2026-12-17): a
 * temporary D5 exception, and no running riscv lane may link this file
 * before then (scripts/buildcheck_riscv32_compile.py arch-riscv checks
 * that no riscv runner names it). */
    .global kernel_invariant_stop
    .type kernel_invariant_stop, %function
kernel_invariant_stop:
    li      t0, 0x2
    csrc    sstatus, t0
1:
    wfi
    j       1b
    .size kernel_invariant_stop, . - kernel_invariant_stop
