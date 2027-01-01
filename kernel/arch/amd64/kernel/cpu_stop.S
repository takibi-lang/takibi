/* The assembly helpers kernel/kernel/cpu_authority.tkb takes from AMD64
 * (GitHub issue #2803), declared by cpu_stop_extern.tkb under the names of
 * arm64's and riscv32's. No logic: no built-in reaches rsp or a word through
 * %gs, and none is added for this (DECISIONS.md 2026-12-28). */
    .text

/* This CPU's index times the per-CPU stack group stride: the third word of
 * the block that the kernel's GS base names (Amd64CpuBlock in
 * boot/cpu.tkb). */
    .globl kernel_cpu_offset
    .type kernel_cpu_offset, @function
kernel_cpu_offset:
    movq %gs:16, %rax
    retq
    .size kernel_cpu_offset, . - kernel_cpu_offset

/* GitHub issue #638: the preempt count of the stack rsp is on, the word 16
 * bytes below the end of its 0x8000-aligned run, as on arm64:
 * (rsp | 0x7fff) - 15. preempt_count_add(delta) -> the count before the add;
 * one xadd, so no interrupt lands inside. */
    .globl preempt_count_add
    .type preempt_count_add, @function
preempt_count_add:
    movq %rsp, %rax
    orq $0x7fff, %rax
    xaddq %rdi, -15(%rax)
    movq %rdi, %rax
    retq
    .size preempt_count_add, . - preempt_count_add

/* preempt_count_at(sp) -> the count of the stack `sp` names. */
    .globl preempt_count_at
    .type preempt_count_at, @function
preempt_count_at:
    orq $0x7fff, %rdi
    movq -15(%rdi), %rax
    retq
    .size preempt_count_at, . - preempt_count_at

    .globl preempt_count_reset
    .type preempt_count_reset, @function
preempt_count_reset:
    movq %rsp, %rax
    orq $0x7fff, %rax
    movq $0, -15(%rax)
    retq
    .size preempt_count_reset, . - preempt_count_reset

    .section .note.GNU-stack,"",@progbits
