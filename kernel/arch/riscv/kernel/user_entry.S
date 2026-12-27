/* GitHub issue #1841 slice 25: the riscv32 leaves of the way into U and back,
 * and of every departure from a kernel stack; the counterpart of
 * kernel/arch/arm64/kernel/user_entry.S. The trap frame, its save and its
 * sret are the compiler's (exception_entry, exception_restore); what a trap
 * from U means is kernel/arch/riscv/kernel/user_entry.tkb's. Nothing here
 * names a trap frame's layout.
 *
 * Current limitations (2026-12-25). Keep this list current.
 * - user_code_sync reaches this hart alone. Another hart that runs the new
 *   code needs a fence.i of its own (an IPI, as for sfence.vma, D58), so
 *   this kernel runs user programs on one hart until that exists (#1844).
 * - The five idle entries branch to kernel_idle_*_reenter
 *   (kernel/kernel/idle.tkb); no tick takes the tick's (kernel_trap.tkb). */
    .section .text, "ax"

    .macro LEAF name
    .global \name
    .type \name, %function
\name:
    .endm

/* user_code_sync(address, length): this hart's instruction fetches see every
 * store it made before. fence.i has no range, so both arguments are unused. */
    .option push
    .option arch, +zifencei
LEAF user_code_sync
    fence.i
    ret
    .size user_code_sync, . - user_code_sync
    .option pop

/* An ordinary kernel context: what the riscv32 ABI has a callee preserve, ra
 * and s0 to s11. tp is the hart's and gp is unused, so neither belongs to the
 * task. No F extension. 13 words; ORDINARY_CONTEXT_BYTES
 * (user_entry_extern.tkb) is the 64 bytes they take on the stack. */
    .equ CONTEXT_BYTES, 64
    .equ CONTEXT_CLOSE_SP, 52

    .macro CONTEXT_WORDS op, base
    \op     ra, 0(\base)
    \op     s0, 4(\base)
    \op     s1, 8(\base)
    \op     s2, 12(\base)
    \op     s3, 16(\base)
    \op     s4, 20(\base)
    \op     s5, 24(\base)
    \op     s6, 28(\base)
    \op     s7, 32(\base)
    \op     s8, 36(\base)
    \op     s9, 40(\base)
    \op     s10, 44(\base)
    \op     s11, 48(\base)
    .endm

/* The Takibi caller chose where this hart goes before it entered one of
 * these. a0 is its private, same-generation saved-SP word and a1 the selected
 * frame or context. Each returns only when the task resumes: 0 when a process
 * chose it, 1 when an interrupt return did. */
LEAF ordinary_depart_exception
    lla     t2, el0_context_resume
    j       ordinary_context_save
    .size ordinary_depart_exception, . - ordinary_depart_exception

LEAF ordinary_depart_idle
    lla     t2, kernel_idle_block_enter
    j       ordinary_context_save
    .size ordinary_depart_idle, . - ordinary_depart_idle

LEAF ordinary_depart_ordinary
    lla     t2, ordinary_resume_from_process_asm
    j       ordinary_context_save
    .size ordinary_depart_ordinary, . - ordinary_depart_ordinary

/* The context first, then the word that publishes it (a release store):
 * another hart may take the task as soon as it sees the word and the run lock
 * lets it, and this hart is still on the stack until sp moves. */
    .type ordinary_context_save, %function
ordinary_context_save:
    csrci   sstatus, 2
    addi    sp, sp, -CONTEXT_BYTES
    CONTEXT_WORDS sw, sp
    fence   rw, w
    sw      sp, 0(a0)
    mv      a0, a1
    jr      t2
    .size ordinary_context_save, . - ordinary_context_save

/* The same for a caller that reserved a slot below its own frames (close, the
 * selected TCP wait): a1 is the slot, and bit 0 of the published word says
 * that the context is there, with the sp to return to in its last word. */
LEAF close_depart_idle
    csrci   sstatus, 2
    CONTEXT_WORDS sw, a1
    sw      sp, CONTEXT_CLOSE_SP(a1)
    ori     t0, a1, 1
    fence   rw, w
    sw      t0, 0(a0)
    j       kernel_idle_block_enter
    .size close_depart_idle, . - close_depart_idle

LEAF ordinary_resume_from_process_asm
    li      a1, 0
    j       ordinary_context_resume
    .size ordinary_resume_from_process_asm, . - ordinary_resume_from_process_asm

LEAF ordinary_resume_from_irq_asm
    li      a1, 1
    j       ordinary_context_resume
    .size ordinary_resume_from_irq_asm, . - ordinary_resume_from_irq_asm

/* No fence here. The departed hart set the task's stack_owner_cpu to unowned
 * under the run lock, after its save and from its next stack, and
 * process_resume_admit read that under the run lock before it gave out this
 * address: that release and that acquire order the loads below. */
    .type ordinary_context_resume, %function
ordinary_context_resume:
    csrci   sstatus, 2
    andi    t0, a0, 1
    bnez    t0, .Lclose_context_resume
    mv      sp, a0
    CONTEXT_WORDS lw, sp
    addi    sp, sp, CONTEXT_BYTES
    mv      a0, a1
    ret
.Lclose_context_resume:
    addi    t0, a0, -1
    CONTEXT_WORDS lw, t0
    lw      sp, CONTEXT_CLOSE_SP(t0)
    mv      a0, a1
    ret
    .size ordinary_context_resume, . - ordinary_context_resume

/* Leave a process's kernel stack for this hart's idle stack and enter the
 * matching reenter, which releases the stack (exit, yield, block) or only
 * idles (tick, boot). The process may change hands only after sp has left its
 * stack. */
LEAF kernel_idle_yield_enter
    lla     t2, kernel_idle_yield_reenter
    j       idle_stack_enter
    .size kernel_idle_yield_enter, . - kernel_idle_yield_enter

LEAF kernel_idle_block_enter
    lla     t2, kernel_idle_block_reenter
    j       idle_stack_enter
    .size kernel_idle_block_enter, . - kernel_idle_block_enter

LEAF kernel_idle_tick_enter
    lla     t2, kernel_idle_tick_reenter
    j       idle_stack_enter
    .size kernel_idle_tick_enter, . - kernel_idle_tick_enter

LEAF kernel_idle_boot_enter
    lla     t2, kernel_idle_boot_reenter
    j       idle_stack_enter
    .size kernel_idle_boot_enter, . - kernel_idle_boot_enter

LEAF kernel_idle_exit_enter
    lla     t2, kernel_idle_exit_reenter
    j       idle_stack_enter
    .size kernel_idle_exit_enter, . - kernel_idle_exit_enter

/* sp = boot_stack_top + (tp / per-core stride) * the idle stacks' stride, as on
 * arm64: the two strides differ. s0 = 0 starts a new call chain. */
    .type idle_stack_enter, %function
idle_stack_enter:
    csrci   sstatus, 2
    lla     t0, secondary_stack_group_end
    lla     t1, secondary_stack_base
    sub     t0, t0, t1
    lla     t1, percpu_stack_group_end
    lla     t3, percpu_stack_base
    sub     t1, t1, t3
    divu    t1, tp, t1
    mul     t0, t0, t1
    lla     t1, boot_stack_top
    add     sp, t1, t0
    mv      s0, zero
    jr      t2
    .size idle_stack_enter, . - idle_stack_enter

/* kernel_invariant_stop_asm (cpu_stop.S) with a frame to report: its address
 * comes in a0, and ra is the caller to name. */
LEAF kernel_invariant_stop_with_frame_asm
    csrci   sstatus, 2
    mv      a2, ra
    mv      a1, a0
    li      a0, 1
    j       kernel_invariant_evidence
    .size kernel_invariant_stop_with_frame_asm, . - kernel_invariant_stop_with_frame_asm

/* The deliberate debugger stop; the trap path steps over the ebreak. */
LEAF kernel_ddb_breakpoint_asm
    ebreak
    ret
    .size kernel_ddb_breakpoint_asm, . - kernel_ddb_breakpoint_asm

/* The caller's sp: a leaf that pushes nothing. */
LEAF kernel_stack_read_sp_riscv
    mv      a0, sp
    ret
    .size kernel_stack_read_sp_riscv, . - kernel_stack_read_sp_riscv

/* GitHub issue #1194: the boot probe's real sret into a hand-made S frame.
 * el1_resume_probe_run(frame, results) keeps on its own stack what the
 * frame's restore overwrites and enters the generated restore. The frame
 * names el1_resume_probe_landing as its sepc; the landing stores what the
 * sret made of the hart and returns to the run's caller. Results: sp, a0, ra,
 * sstatus, sscratch, tp. Reaching the landing at all shows sepc, and reading
 * sstatus there shows S. One hart runs it, at boot. */
    .section .bss
    .balign 4
el1_resume_probe_state:
    .skip 8                     /* the saved sp, the results pointer */

    .section .text, "ax"
LEAF el1_resume_probe_run
    addi    sp, sp, -CONTEXT_BYTES
    CONTEXT_WORDS sw, sp
    csrr    t0, sstatus
    sw      t0, 52(sp)
    sw      tp, 56(sp)
    lla     t0, el1_resume_probe_state
    sw      sp, 0(t0)
    sw      a1, 4(t0)
    j       el0_context_resume
    .size el1_resume_probe_run, . - el1_resume_probe_run

    .type el1_resume_probe_landing, %function
el1_resume_probe_landing:
    csrrci  t2, sstatus, 2
    lla     t0, el1_resume_probe_state
    lw      t1, 4(t0)
    sw      sp, 0(t1)
    sw      a0, 4(t1)
    sw      ra, 8(t1)
    sw      t2, 12(t1)
    csrr    t2, sscratch
    sw      t2, 16(t1)
    sw      tp, 20(t1)
    lw      sp, 0(t0)
    CONTEXT_WORDS lw, sp
    lw      tp, 56(sp)
    lw      t0, 52(sp)
    addi    sp, sp, CONTEXT_BYTES
    csrw    sstatus, t0
    ret
    .size el1_resume_probe_landing, . - el1_resume_probe_landing

LEAF el1_resume_probe_landing_address_asm
    lla     a0, el1_resume_probe_landing
    ret
    .size el1_resume_probe_landing_address_asm, . - el1_resume_probe_landing_address_asm
