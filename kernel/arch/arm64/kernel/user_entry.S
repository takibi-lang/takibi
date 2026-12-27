/* EL1/EL0 transition and register-frame mechanics only. Syscall policy and
 * process lifetime remain in Takibi. Every EL0 entry, PID 1's first one
 * included (GitHub issue #831), resumes a saved frame through the generated
 * el0_context_resume; nothing here builds a first entry of its own.
 */
    .include "kernel/arch/arm64/kernel/exception_context.inc"

    /* GitHub issue #228: the EL0 syscall-ABI test payload that used to
     * live here (initial_user_payload/_end) is now compiled from
     * kernel/arch/arm64/kernel/user_payload.tkb and
     * user_payload_asm.S, linked standalone into a flat binary
     * (user_payload.ld) and embedded into the kernel image with
     * embed_file -- see kernel/kernel/syscall.tkb's initial_user_load
     * and the Makefile's KERNEL_USER_PAYLOAD_BIN rule. */

    .section .text, "ax"
    .global user_code_sync
user_code_sync:
    /* Both CTR_EL0 fields encode log2 of the line size in words.
     * Keep the original bounds and align independently for each cache. */
    mov     x3, x0
    add     x2, x0, x1
    mrs     x4, ctr_el0
    mov     x5, #4
    ubfx    x6, x4, #16, #4
    lsl     x6, x5, x6
    sub     x7, x6, #1
    bic     x0, x3, x7
.Ldcache_sync:
    dc      cvau, x0
    add     x0, x0, x6
    cmp     x0, x2
    b.lo    .Ldcache_sync
    dsb     ish
    and     x6, x4, #0xf
    lsl     x6, x5, x6
    sub     x7, x6, #1
    bic     x0, x3, x7
.Licache_sync:
    ic      ivau, x0
    add     x0, x0, x6
    cmp     x0, x2
    b.lo    .Licache_sync
    dsb     ish
    isb
    ret

    .global el0_sync_body
    .type el0_sync_body, %function
el0_sync_body:
    EXC_CONTEXT_SAVE
    /* The user x29 is saved above and restored on return. Kernel callees
     * start at an explicit frame-chain boundary rather than inheriting a
     * user-controlled pointer into stale kernel-stack contents. */
    mov     x29, xzr

    /* Lower-EL synchronous exceptions are SVC64 syscalls, data aborts that
     * the process's address space may resolve (.Ldata_abort), or faults. A
     * fault, and a data abort the kernel does not resolve, ends the process
     * with the fault's signal (.Lel0_fault, GitHub issue #1373); it used to
     * fail-stop the kernel. */
.Lsyscall_dispatch:
    mrs     x0, esr_el1
    lsr     x1, x0, #26
    cmp     x1, #0x24          /* Data Abort taken without a change in EL */
    b.eq    .Ldata_abort
    cmp     x1, #0x15          /* SVC instruction execution in AArch64 */
    b.ne    .Lel0_fault

    /* GitHub issue #187: exception entry unconditionally masks DAIF, so
     * without this, any syscall whose handling reaches a real
     * interrupt_wait() (RP1 USB xHCI's disk I/O completion) blocks
     * forever -- its own xhci_irq_handler ISR can never be taken while I
     * is masked, so the paired wfe/sev never wakes. Safe to clear here:
     * a nested IRQ lands on this same SP_EL1 stack, strictly below this
     * frame, and el1_current_irq_entry's own save/restore does not touch
     * any state already saved above. .Lsyscall_resume's eret restores the
     * ORIGINAL captured SPSR_EL1 (including EL0's enabled IRQ state), and the
     * next exception entry re-masks DAIF regardless, so this only widens
     * the window during which THIS syscall's own handling can be
     * interrupted. */
    msr     DAIFClr, #0x2

    /* GitHub issue #1769: x0 still holds the syndrome read above with IRQs
     * masked. ESR_EL1 is per CPU, not part of this frame: once IRQs are
     * open, a real EL1 preemption window may switch this task out and
     * another task's exception on this CPU overwrite it, so it is not read
     * again here. */
.Lsyscall_args:
    ldr     x1, [sp, #64]
    ldr     x2, [sp, #0]
    ldr     x3, [sp, #8]
    ldr     x4, [sp, #16]
    ldr     x5, [sp, #24]
    ldr     x6, [sp, #32]
    /* GitHub issue #627: the frame itself, for a signal frame. */
    mov     x7, sp
    bl      kernel_syscall_dispatch
.Lsyscall_action:
    mov     x6, x0
    mov     x7, x1
    cmp     x6, #1
    b.eq    .Lsyscall_resume
    cmp     x6, #2
    b.eq    .Lsyscall_exit
    cmp     x6, #3
    b.eq    .Lsyscall_clone_child
    cmp     x6, #4
    b.eq    .Lsyscall_clone_parent
    cmp     x6, #5
    b.eq    .Lsyscall_block
    cmp     x6, #6
    b.eq    .Lsyscall_wait_interrupt
    mov     x0, #8
    mov     x1, sp
    b       el1_exception_evidence_from_frame

.Ldata_abort:
    /* GitHub issues #2735 and #2738: the handler takes the address space's
     * maps lock. Another CPU holds it while it walks a range of pages, and on
     * x86 that holder waits for every CPU to take its TLB flush, so no CPU
     * waits for the lock with IRQs masked. ESR and FAR are per CPU and are
     * read before IRQs open (GitHub issue #1769); x19 and x20 are
     * callee-saved and keep them for .Lel0_fault. */
    mrs     x1, far_el1
    mov     x19, x0
    mov     x20, x1
    msr     DAIFClr, #0x2
    bl      kernel_process_handle_el0_data_abort
    cbz     x0, .Lel0_fault_saved
    /* A tick taken at EL1 while the handler ran only asks for a reschedule
     * (KERNEL_PREEMPTIBLE is 0). So the resolved fault leaves as a syscall
     * does, which switches if one is asked for, delivers a pending signal
     * and masks IRQs for its eret. The value it stores is the user's x0. */
    mov     x0, sp
    ldr     x1, [sp, #EXC_CONTEXT_X0]
    b       kernel_syscall_resume_return

.Lel0_fault:
    /* GitHub issue #1373: the process ends with the fault's signal through
     * the exit syscall's own tail, so it gets the same action table and,
     * like that syscall, runs with IRQs unmasked (see #187 above). ESR and
     * FAR are read first, with IRQs masked, or are still in x19 and x20 from
     * .Ldata_abort. The saved frame is passed as the third argument.
     * kernel_el0_fault_dispatch answers (0, 0) with no process
     * running here or for PID 1, which the table's default fail-stops with
     * this frame's evidence, as before #1373. */
    /* Kept across the call (callee-saved) for the fail-stop below. */
    mrs     x19, esr_el1
    mrs     x20, far_el1
.Lel0_fault_saved:
    mov     x0, x19
    mov     x1, x20
    msr     DAIFClr, #0x2
    mov     x2, sp
    bl      kernel_el0_fault_dispatch
    cbnz    x0, .Lsyscall_action
    /* The fail-stop answer enters the evidence path with IRQs masked, as
     * every lower-EL fault did before #1373. That path reads ESR, FAR, ELR
     * and SPSR from the registers, and an IRQ taken at EL1 while the
     * dispatch ran unmasked overwrote ELR and SPSR with the interrupted
     * kernel PC (a land's oops lane reported elr in irq_priority_mask_write).
     * Put the fault's own values back first: ESR and FAR as read above,
     * ELR and SPSR from this frame. */
    msr     DAIFSet, #0x2
    msr     esr_el1, x19
    msr     far_el1, x20
    ldr     x2, [sp, #EXC_CONTEXT_ELR_EL1]
    msr     elr_el1, x2
    ldr     x2, [sp, #EXC_CONTEXT_SPSR_EL1]
    msr     spsr_el1, x2
    mov     x0, #8
    mov     x1, sp
    b       el1_exception_evidence_from_frame

.Lsyscall_clone_child:
    // GitHub issue #221 Step 4: moved to kernel_syscall_clone_child_return
    // (.tkb), which replaces the hand-written EXC_CONTEXT_SIZE-word copy
    // loop with slice_copy and ends by sharing kernel_syscall_resume_return.
    mov     x0, sp
    mov     x1, x7
    b       kernel_syscall_clone_child_return

.Lclone_context_fail:
    mov     x1, sp
    mov     x0, #8
    b       el1_exception_evidence_from_frame

.Lsyscall_clone_parent:
    // GitHub issue #221 Step 6: moved to kernel_syscall_clone_parent_return
    // (.tkb) -- this is the exact bug fixed in commit 8db27e3 (see that
    // function's own comment for why keeping parent_sp as a plain .tkb local
    // across the reap call, instead of a hand-picked register, matters).
    mov     x0, x7
    b       kernel_syscall_clone_parent_return

.Lsyscall_block:
    // GitHub issue #221 Step 2: moved to kernel_syscall_block_return (.tkb),
    // which ends in the single shared el0_context_resume/kernel_syscall_fail_stop
    // primitives above instead of hand-rolling the restore-and-eret sequence.
    mov     x0, sp
    b       kernel_syscall_block_return

.Lsyscall_wait_interrupt:
    /* Wait for an interrupt, then run this same syscall again --
     * .Lsyscall_args reloads every argument from the saved frame, so a
     * retry re-asks the question rather than resuming a
     * half-finished answer.
     *
     * interrupt_notify() emits SEV, so WFE retains an event that arrives
     * between the readiness check and entering the wait.
     *
     * GitHub issue #448: this is also what the kernel does when EVERY
     * process is blocked. It used to be reached only by a UART waiter with
     * nobody else to run, and was named for that; a wait4 that finds no
     * runnable successor now lands here too instead of fail-stopping,
     * which is why the name no longer says UART. It is this kernel's idle
     * loop, standing on whichever process asked last. */
    wfe
    /* GitHub issue #1769: this is an SVC by construction, and IRQs are
     * open here, so ESR_EL1 may hold another task's syndrome: pass the SVC
     * class (EC 0x15, the only field the dispatch reads) rather than
     * re-reading it. */
    movz    x0, #0x5400, lsl #16
    b       .Lsyscall_args

    /* GitHub issue #1080: action 8, execve's child exec, is gone from this
     * table. kernel_syscall_dispatch runs that tail itself
     * (kernel_syscall_child_exec_return) and never returns here with it, so
     * the argv page it carries never becomes a bare register. */

.Lsyscall_resume:
    // GitHub issue #221 Step 3: moved to kernel_syscall_resume_return (.tkb).
    // Label kept (not renamed) since .Lsyscall_clone_child also branches here
    // directly to share the same resume-with-reschedule-check tail.
    mov     x0, sp
    mov     x1, x7
    b       kernel_syscall_resume_return

.Lsyscall_exit:
    // GitHub issue #831: only PID 1 exits through here -- every other
    // process has a parent and leaves through .Lsyscall_clone_parent. PID 1
    // has no EL1 caller to return to any more (it starts from a saved frame
    // on its own kernel stack), and its exit stops the kernel, as Linux's
    // "Attempted to kill init" does.
    mov     x0, x7
    b       kernel_syscall_init_exit

    .global el0_context_set_x0_asm
el0_context_set_x0_asm:
    str     x1, [x0, #EXC_CONTEXT_X0]
    ret

    .global el0_context_set_elr_el1
el0_context_set_elr_el1:
    str     x1, [x0, #EXC_CONTEXT_ELR_EL1]
    ret

    .global el0_context_set_sp_el0
el0_context_set_sp_el0:
    str     x1, [x0, #EXC_CONTEXT_SP_EL0]
    ret

    .global el0_context_set_tpidr_el0
el0_context_set_tpidr_el0:
    str     x1, [x0, #EXC_CONTEXT_TPIDR_EL0]
    ret

    .global el0_context_retry_syscall_asm
el0_context_retry_syscall_asm:
    ldr     x1, [x0, #EXC_CONTEXT_ELR_EL1]
    sub     x1, x1, #4
    str     x1, [x0, #EXC_CONTEXT_ELR_EL1]
    ret

// GitHub issue #221 Step 2+: the single shared consumer for every action tail
// that resumes some already-fully-populated EL0 frame (the current frame with
// only a few fields changed, or an entirely different process's saved frame).
// Every `.Lsyscall_*` tail that used to hand-roll `EXC_CONTEXT_RESTORE; add sp,
// sp, #EXC_CONTEXT_SIZE; eret` itself now instead tail-branches into a small
// .tkb function that ends by calling this -- there is exactly one place left
// in the whole kernel that performs this restore-and-eret sequence, so two
// different code paths can no longer race to set elr_el1/sp_el0 and have one
// silently undone by the other's unconditional reload (see commit 8db27e3's
// first bug for the failure mode this replaces).
//
// GitHub issue #1194: the boot probe's real eret into a hand-made El1 frame.
// el1_resume_probe_run(frame, results) saves on the caller's stack everything
// the frame's restore overwrites and AAPCS or the caller needs back, and enters
// the one generated restore. The frame names el1_resume_probe_landing as its
// PC; the landing stores what the eret made of the CPU, then returns to the
// run's caller. Results: sp, x0, x30, d31, sp_el0, CurrentEL (bits 3:2 hold the
// level), SPSel, DAIF, PAN here, PAN in the caller (both 0 without FEAT_PAN,
// whose register does not exist). Assembly stays a leaf: it comes back to its caller, and
// every decision about the result is the caller's.
    .section .bss
    .balign 8
el1_resume_probe_state:
    .skip 24                    // the saved sp, the results pointer, the caller's PAN

    .macro EL1_RESUME_PROBE_READ_PAN out, done
    mrs     \out, ID_AA64MMFR1_EL1
    ubfx    \out, \out, #20, #4
    cbz     \out, \done
    mrs     \out, s3_0_c4_c2_3
\done:
    .endm

    .section .text, "ax"
    .global el1_resume_probe_run
    .type el1_resume_probe_run, %function
el1_resume_probe_run:
    sub     sp, sp, #208
    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    stp     d8, d9, [sp, #96]
    stp     d10, d11, [sp, #112]
    stp     d12, d13, [sp, #128]
    stp     d14, d15, [sp, #144]
    mrs     x9, fpcr
    mrs     x10, fpsr
    stp     x9, x10, [sp, #160]
    mrs     x9, sp_el0
    mrs     x10, tpidr_el0
    stp     x9, x10, [sp, #176]
    mrs     x9, daif
    str     x9, [sp, #192]
    adrp    x9, el1_resume_probe_state
    add     x9, x9, :lo12:el1_resume_probe_state
    mov     x10, sp
    stp     x10, x1, [x9]
    EL1_RESUME_PROBE_READ_PAN x10, .Lel1_resume_probe_pan_saved
    str     x10, [x9, #16]
.Lordinary_legacy_exception:
    b       el0_context_resume
    .size el1_resume_probe_run, . - el1_resume_probe_run

/* The Takibi caller selects the target kind before entering these leaves.
 * x0 is its private, same-generation saved-SP destination and x1 is the
 * selected SP. The common leaf publishes only after saving the AAPCS64
 * context, while this CPU still owns the stack. */
    .global ordinary_depart_exception
    .type ordinary_depart_exception, %function
ordinary_depart_exception:
    adr     x5, .Lordinary_legacy_exception
    b       arm64_ordinary_context_save
    .size ordinary_depart_exception, .-ordinary_depart_exception

    .global ordinary_depart_idle
    .type ordinary_depart_idle, %function
ordinary_depart_idle:
    adr     x5, kernel_idle_block_enter
    b       arm64_ordinary_context_save
    .size ordinary_depart_idle, .-ordinary_depart_idle

    .global ordinary_depart_ordinary
    .type ordinary_depart_ordinary, %function
ordinary_depart_ordinary:
    adr     x5, ordinary_resume_from_process_asm
    b       arm64_ordinary_context_save
    .size ordinary_depart_ordinary, .-ordinary_depart_ordinary

    .type arm64_ordinary_context_save, %function
arm64_ordinary_context_save:
    msr     DAIFSet, #0x2
    sub     sp, sp, #176
    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    stp     d8, d9, [sp, #96]
    stp     d10, d11, [sp, #112]
    stp     d12, d13, [sp, #128]
    stp     d14, d15, [sp, #144]
    mrs     x3, fpcr
    mrs     x4, fpsr
    stp     x3, x4, [sp, #160]
    mov     x2, sp
    stlr    x2, [x0]
    mov     x0, x1
    br      x5
    .size arm64_ordinary_context_save, .-arm64_ordinary_context_save

/* Reserved idle continuation (close, selected EL0 TCP wait). x0 names the
 * process's saved-SP field and x1 names the caller's reserved 192-byte slot. */
    .global close_depart_idle
    .type close_depart_idle, %function
close_depart_idle:
    msr     DAIFSet, #0x2
    stp     x19, x20, [x1, #0]
    stp     x21, x22, [x1, #16]
    stp     x23, x24, [x1, #32]
    stp     x25, x26, [x1, #48]
    stp     x27, x28, [x1, #64]
    stp     x29, x30, [x1, #80]
    stp     d8, d9, [x1, #96]
    stp     d10, d11, [x1, #112]
    stp     d12, d13, [x1, #128]
    stp     d14, d15, [x1, #144]
    mrs     x3, fpcr
    mrs     x4, fpsr
    stp     x3, x4, [x1, #160]
    mov     x2, sp
    str     x2, [x1, #176]
    orr     x2, x1, #1
    stlr    x2, [x0]
    b       kernel_idle_block_enter
    .size close_depart_idle, .-close_depart_idle

    .global ordinary_resume_from_process_asm
    .type ordinary_resume_from_process_asm, %function
ordinary_resume_from_process_asm:
    mov     x1, #0
    tbnz    x0, #0, arm64_close_context_resume
    b       arm64_ordinary_context_resume
    .size ordinary_resume_from_process_asm, .-ordinary_resume_from_process_asm

    .global ordinary_resume_from_irq_asm
    .type ordinary_resume_from_irq_asm, %function
ordinary_resume_from_irq_asm:
    mov     x1, #1
    tbnz    x0, #0, arm64_close_context_resume
    b       arm64_ordinary_context_resume
    .size ordinary_resume_from_irq_asm, .-ordinary_resume_from_irq_asm

    .type arm64_ordinary_context_resume, %function
arm64_ordinary_context_resume:
    msr     DAIFSet, #0x2
    mov     sp, x0
    ldp     x19, x20, [sp, #0]
    ldp     x21, x22, [sp, #16]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #48]
    ldp     x27, x28, [sp, #64]
    ldp     x29, x30, [sp, #80]
    ldp     d8, d9, [sp, #96]
    ldp     d10, d11, [sp, #112]
    ldp     d12, d13, [sp, #128]
    ldp     d14, d15, [sp, #144]
    ldp     x3, x4, [sp, #160]
    msr     fpcr, x3
    msr     fpsr, x4
    mov     x0, x1
    add     sp, sp, #176
    ret
    .size arm64_ordinary_context_resume, .-arm64_ordinary_context_resume

    .type arm64_close_context_resume, %function
arm64_close_context_resume:
    msr     DAIFSet, #0x2
    bic     x0, x0, #1
    ldp     x19, x20, [x0, #0]
    ldp     x21, x22, [x0, #16]
    ldp     x23, x24, [x0, #32]
    ldp     x25, x26, [x0, #48]
    ldp     x27, x28, [x0, #64]
    ldp     x29, x30, [x0, #80]
    ldp     d8, d9, [x0, #96]
    ldp     d10, d11, [x0, #112]
    ldp     d12, d13, [x0, #128]
    ldp     d14, d15, [x0, #144]
    ldp     x3, x4, [x0, #160]
    msr     fpcr, x3
    msr     fpsr, x4
    ldr     x2, [x0, #176]
    mov     sp, x2
    mov     x0, x1
    ret
    .size arm64_close_context_resume, .-arm64_close_context_resume

    .type el1_resume_probe_landing, %function
el1_resume_probe_landing:
    adrp    x9, el1_resume_probe_state
    add     x9, x9, :lo12:el1_resume_probe_state
    ldp     x10, x11, [x9]
    mov     x12, sp
    stp     x12, x0, [x11, #0]
    fmov    x12, d31
    stp     x30, x12, [x11, #16]
    mrs     x12, sp_el0
    mrs     x13, CurrentEL
    stp     x12, x13, [x11, #32]
    mrs     x12, SPSel
    mrs     x13, daif
    stp     x12, x13, [x11, #48]
    EL1_RESUME_PROBE_READ_PAN x12, .Lel1_resume_probe_pan_seen
    ldr     x13, [x9, #16]
    stp     x12, x13, [x11, #64]
    mov     sp, x10
    ldp     x19, x20, [sp, #0]
    ldp     x21, x22, [sp, #16]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #48]
    ldp     x27, x28, [sp, #64]
    ldp     x29, x30, [sp, #80]
    ldp     d8, d9, [sp, #96]
    ldp     d10, d11, [sp, #112]
    ldp     d12, d13, [sp, #128]
    ldp     d14, d15, [sp, #144]
    ldp     x9, x10, [sp, #160]
    msr     fpcr, x9
    msr     fpsr, x10
    ldp     x9, x10, [sp, #176]
    msr     sp_el0, x9
    msr     tpidr_el0, x10
    ldr     x9, [sp, #192]
    msr     daif, x9
    add     sp, sp, #208
    ret
    .size el1_resume_probe_landing, . - el1_resume_probe_landing

// GitHub issue #638 stage 8: the code a real EL1 preemption interrupts.
// el1_preempt_spin_asm(rounds) -> 1 when every register it filled still holds its
// pattern after `rounds` turns of the loop, 0 otherwise. A tick may switch only
// with its PC between the begin and end labels
// (kernel/kernel/el1_preempt_scenario.tkb), so the frame it saves is this
// function's, on the syscall's stack, and the check is what the eret that
// resumes it restored, on whichever CPU took it. Caller-saved registers are
// used on purpose: only a frame brings those back. Assembly stays a leaf.
    .global el1_preempt_spin_asm
    .type el1_preempt_spin_asm, %function
el1_preempt_spin_asm:
    sub     sp, sp, #48
    stp     x19, x20, [sp, #0]
    stp     d8, d9, [sp, #16]
    mov     x19, sp
    movz    x9, #0x638
    add     x10, x9, #1
    add     x11, x9, #2
    add     x12, x9, #3
    add     x13, x9, #4
    add     x14, x9, #5
    add     x15, x9, #6
    add     x16, x9, #7
    add     x17, x9, #8
    add     x20, x9, #9
    fmov    d8, x9
    fmov    d9, x10
    fmov    d0, x11
    fmov    d31, x12
el1_preempt_spin_begin:
    subs    x0, x0, #1
    b.ne    el1_preempt_spin_begin
el1_preempt_spin_end:
    mov     x0, #0
    mov     x2, sp
    cmp     x19, x2
    b.ne    .Lel1_preempt_spin_done
    movz    x1, #0x638
    cmp     x9, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x10, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x11, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x12, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x13, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x14, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x15, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x16, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x17, x1
    b.ne    .Lel1_preempt_spin_done
    add     x1, x1, #1
    cmp     x20, x1
    b.ne    .Lel1_preempt_spin_done
    fmov    x1, d8
    cmp     x1, x9
    b.ne    .Lel1_preempt_spin_done
    fmov    x1, d9
    cmp     x1, x10
    b.ne    .Lel1_preempt_spin_done
    fmov    x1, d0
    cmp     x1, x11
    b.ne    .Lel1_preempt_spin_done
    fmov    x1, d31
    cmp     x1, x12
    b.ne    .Lel1_preempt_spin_done
    mov     x0, #1
.Lel1_preempt_spin_done:
    ldp     x19, x20, [sp, #0]
    ldp     d8, d9, [sp, #16]
    add     sp, sp, #48
    ret
    .size el1_preempt_spin_asm, . - el1_preempt_spin_asm

    .global el1_preempt_spin_begin_address_asm
    .type el1_preempt_spin_begin_address_asm, %function
el1_preempt_spin_begin_address_asm:
    adrp    x0, el1_preempt_spin_begin
    add     x0, x0, :lo12:el1_preempt_spin_begin
    ret
    .size el1_preempt_spin_begin_address_asm, . - el1_preempt_spin_begin_address_asm

    .global el1_preempt_spin_end_address_asm
    .type el1_preempt_spin_end_address_asm, %function
el1_preempt_spin_end_address_asm:
    adrp    x0, el1_preempt_spin_end
    add     x0, x0, :lo12:el1_preempt_spin_end
    ret
    .size el1_preempt_spin_end_address_asm, . - el1_preempt_spin_end_address_asm

    .global el1_resume_probe_landing_address_asm
    .type el1_resume_probe_landing_address_asm, %function
el1_resume_probe_landing_address_asm:
    adrp    x0, el1_resume_probe_landing
    add     x0, x0, :lo12:el1_resume_probe_landing
    ret
    .size el1_resume_probe_landing_address_asm, . - el1_resume_probe_landing_address_asm

// el0_context_resume itself is no longer hand-written here -- GitHub issue
// #227 item 1's follow-up generates it from kernel/arch/arm64/kernel/
// exception_frame.tkb's `exception_restore el0_context_resume { ... }`
// declaration (lib/llvm_gen.ml's gen_exception_restore). Its own critical
// ordering requirement carried over exactly: `msr DAIFSet` MUST precede
// `mov sp, x0`, not follow it -- `mov sp, x0` switches SP_EL1 to the frame
// being resumed, which on a scheduler switch is a DIFFERENT process's
// kernel stack, and an interrupt taken in the window before DAIF.I is
// masked would build its own exception frame below that new stack instead
// of below the one this syscall actually ran on. The extern fn declaration
// below (kernel/arch/arm64/kernel/user_entry_extern.tkb) is unchanged --
// that is still what lets ordinary .tkb code call it.

/* GitHub issue #638 stage 2: kernel_cpu_offset() -> usize, this core's
 * TPIDR_EL1 (its index times the per-core stack group stride, set by each
 * core's entry path). One register move and no logic: the compiler has no
 * builtin for TPIDR_EL1 (DECISIONS 2026-10-25, after the 2026-10-19 rule),
 * and everything decided from the value is in cpu_authority.tkb's
 * preempt_slot(), its one caller (the compiler caller policy). */
/* GitHub issue #638: the preempt count of the stack SP stands on, the 16-byte
 * word at the top of its 0x8000-aligned run (KERNEL_STACK_TOP_RESERVE,
 * scripts/check_kernel_stack_top_reserve.py): sp | 0x7fff is the run's last
 * byte, so the word is 15 below it. Only the task on that stack writes it, so
 * the read-modify-write needs no mask and no atomic.
 * preempt_count_add(delta) -> the count before the add. */
    .global preempt_count_add
    .type preempt_count_add, %function
preempt_count_add:
    mov     x1, sp
    orr     x1, x1, #0x7fff
    ldur    x2, [x1, #-15]
    add     x3, x2, x0
    stur    x3, [x1, #-15]
    mov     x0, x2
    ret
    .size preempt_count_add, . - preempt_count_add

/* GitHub issue #638 stage 8: preempt_count_at(sp) -> the count of the stack
 * `sp` names, the same word preempt_count_add reaches from SP. The IRQ-return
 * consult reads the interrupted frame's stack through it. */
    .global preempt_count_at
    .type preempt_count_at, %function
preempt_count_at:
    orr     x0, x0, #0x7fff
    ldur    x0, [x0, #-15]
    ret
    .size preempt_count_at, . - preempt_count_at

    .global preempt_count_reset
    .type preempt_count_reset, %function
preempt_count_reset:
    mov     x1, sp
    orr     x1, x1, #0x7fff
    stur    xzr, [x1, #-15]
    ret
    .size preempt_count_reset, . - preempt_count_reset

    .global kernel_cpu_offset
    .type kernel_cpu_offset, %function
kernel_cpu_offset:
    mrs     x0, tpidr_el1
    ret

/* GitHub issue #1095: kernel_ddb_dcache_clean_invalidate(address), clean
 * and invalidate the data-cache line holding `address` to the point of
 * coherency, then wait for it. No logic: the compiler has no builtin for
 * dc civac (DECISIONS 2026-10-25). Clean+invalidate is safe whichever side
 * owns the line: a dirty CPU line is written back rather than discarded.
 * Its one caller is rp1_gem.tkb's kernel_net_rx_frame_pending(), DDB's
 * lock-free RX look (the compiler caller policy). */
    .global kernel_ddb_dcache_clean_invalidate
    .type kernel_ddb_dcache_clean_invalidate, %function
kernel_ddb_dcache_clean_invalidate:
    dc      civac, x0
    dsb     ish
    ret


// Explicit invariant stops capture the incoming return PC before any BL.
// FrameRef is a one-word ABI: optional context arrives in x0, never an
// exception-origin claim. Tail transfer preserves the original caller.
    .global kernel_invariant_stop_asm
    .type kernel_invariant_stop_asm, %function
kernel_invariant_stop_asm:
    msr     daifset, #0xf
    mov     x2, x30
    mov     x1, xzr
    mov     x0, #1
    b       kernel_invariant_evidence
    .size kernel_invariant_stop_asm, .-kernel_invariant_stop_asm

    .global kernel_invariant_stop_with_frame_asm
    .type kernel_invariant_stop_with_frame_asm, %function
kernel_invariant_stop_with_frame_asm:
    msr     daifset, #0xf
    mov     x2, x30
    mov     x1, x0
    mov     x0, #1
    b       kernel_invariant_evidence
    .size kernel_invariant_stop_with_frame_asm, .-kernel_invariant_stop_with_frame_asm

    /* Takibi-owned deliberate debugger stop. The generated Current-EL sync
     * entry saves/restores ExceptionFrame; this helper only emits BRK. */
    .global kernel_ddb_breakpoint_asm
    .global kernel_ddb_breakpoint_start
    .global kernel_ddb_breakpoint_end
    .type kernel_ddb_breakpoint_asm, %function
kernel_ddb_breakpoint_start:
kernel_ddb_breakpoint_asm:
    stp     x29, x30, [sp, #-16]!
    mov     x29, sp
    brk     #0x544b
    ldp     x29, x30, [sp], #16
    ret
kernel_ddb_breakpoint_end:
    .size kernel_ddb_breakpoint_asm, .-kernel_ddb_breakpoint_asm

    /* One faultable instruction for DDB memory inspection. The caller
     * publishes the exact expected FAR before entering. On a matching
     * Current-EL data abort, kernel_ddb_sync_dispatch replaces ELR with
     * kernel_ddb_memory_fault_return; exception restore then resumes at
     * the zero-result return below with the original x30 intact. */
    .global kernel_ddb_guarded_read_u8
kernel_ddb_guarded_read_u8:
    ldrb    w0, [x0]
    ret

    .global kernel_ddb_memory_fault_return
kernel_ddb_memory_fault_return:
    mov     x0, #0
    ret

    /* DDB's guarded read nests a synchronous exception inside an IRQ.  An
     * interrupted EL0 sync handler still needs its original syndrome after
     * that IRQ returns, so restore the two fault-state registers together. */
    .global kernel_ddb_restore_fault_state
kernel_ddb_restore_fault_state:
    msr     esr_el1, x0
    msr     far_el1, x1
    ret

    /* Non-resumable tail for every other generated Current-EL sync frame. */
    .global kernel_current_sync_fail_stop
kernel_current_sync_fail_stop:
    mov     x1, x0
    mov     x0, #0
    b       el1_exception_evidence_from_frame

    .global crash_snapshot_read_sp_el0_asm
crash_snapshot_read_sp_el0_asm:
    mrs     x0, sp_el0
    ret

/* The CURRENT (EL1) stack pointer, which no MRS reads -- SP is not a system
 * register.  A leaf with no frame, so SP here is still the caller's: the
 * return address is in x30 and nothing has been pushed. */
    .global kernel_stack_read_sp_el1
kernel_stack_read_sp_el1:
    mov     x0, sp
    ret

    .global crash_snapshot_read_tpidr_el0_asm
crash_snapshot_read_tpidr_el0_asm:
    mrs     x0, tpidr_el0
    ret

    .global crash_snapshot_read_ttbr0_el1
crash_snapshot_read_ttbr0_el1:
    mrs     x0, ttbr0_el1
    ret

// output[0..4] = ExceptionFrame's SP_EL0, ELR_EL1, SPSR_EL1, TPIDR_EL0.
// The offsets come from exception_context.inc's compiler-generated .equ
// constants, so this copies only the existing frame ABI rather than defining
// a second layout for debugger consumers.
    .global crash_snapshot_copy_saved_frame
crash_snapshot_copy_saved_frame:
    ldr     x2, [x0, #EXC_CONTEXT_SP_EL0]
    str     x2, [x1, #0]
    ldr     x2, [x0, #EXC_CONTEXT_ELR_EL1]
    str     x2, [x1, #8]
    ldr     x2, [x0, #EXC_CONTEXT_SPSR_EL1]
    str     x2, [x1, #16]
    ldr     x2, [x0, #EXC_CONTEXT_TPIDR_EL0]
    str     x2, [x1, #24]
    ret

/* Leave a process's kernel stack for this CPU's idle stack, then branch to
 * the matching reenter in kernel/kernel/idle.tkb, which releases
 * the stack (exit, yield, block) or only idles (tick). Every core takes the
 * same path (GitHub issue #821): its idle stack is entry <core index> of the
 * array that starts at the boot stack (link.ld), entries 1 to 3 being the
 * secondaries' PSCI boot stacks, so every core idles on the stack it booted
 * on; core 0's is free once main() has handed off (#831), and main() never
 * returns. Current-EL interrupts still
 * dispatch on the separate per-CPU IRQ stack selected by generated exception
 * entry. The process may change hands only after SP has left its stack. */
    .global kernel_idle_yield_enter
    .type kernel_idle_yield_enter, %function
kernel_idle_yield_enter:
    msr     DAIFSet, #0x2
    adr     x5, kernel_idle_yield_reenter
    b       .Lidle_stack

/* GitHub issue #583: a process just published Blocked with no successor;
 * the reenter releases its stack without changing its state. */
    .global kernel_idle_block_enter
    .type kernel_idle_block_enter, %function
kernel_idle_block_enter:
    msr     DAIFSet, #0x2
    adr     x5, kernel_idle_block_reenter
    b       .Lidle_stack

/* GitHub issue #582: the tick's leave. Entered from a lower-EL timer
 * interrupt's handler on this CPU's IRQ stack, after the EOI, once the
 * interrupted process was published Ready. Its stack was released at IRQ
 * entry, so the reenter only idles. */
    .global kernel_idle_tick_enter
    .type kernel_idle_tick_enter, %function
kernel_idle_tick_enter:
    msr     DAIFSet, #0x2
    adr     x5, kernel_idle_tick_reenter
    b       .Lidle_stack

/* GitHub issue #831: main()'s end. Core 0 leaves its boot stack for its
 * idle stack, as every other leave does, once the boot context has been
 * given back and PID 1 published (kernel_process_boot_handoff). */
    .global kernel_idle_boot_enter
    .type kernel_idle_boot_enter, %function
kernel_idle_boot_enter:
    msr     DAIFSet, #0x2
    adr     x5, kernel_idle_boot_reenter
    b       .Lidle_stack

    .global kernel_idle_exit_enter
    .type kernel_idle_exit_enter, %function
kernel_idle_exit_enter:
    msr     DAIFSet, #0x2
    adr     x5, kernel_idle_exit_reenter
/* x1 = boot_stack_top + (TPIDR_EL1 / per-core stride) * idle stride */
.Lidle_stack:
    adrp    x1, boot_stack_top
    add     x1, x1, :lo12:boot_stack_top
    mrs     x2, tpidr_el1
    adrp    x3, percpu_stack_group_end
    add     x3, x3, :lo12:percpu_stack_group_end
    adrp    x4, percpu_stack_base
    add     x4, x4, :lo12:percpu_stack_base
    sub     x3, x3, x4
    udiv    x2, x2, x3
    adrp    x3, secondary_stack_group_end
    add     x3, x3, :lo12:secondary_stack_group_end
    adrp    x4, secondary_stack_base
    add     x4, x4, :lo12:secondary_stack_base
    sub     x3, x3, x4
    madd    x1, x2, x3, x1
    mov     sp, x1
    mov     x29, xzr
    br      x5

/* GitHub issue #1032: the user-access window's per-architecture leaves.
 * PSTATE.PAN=1 makes every EL1 data access to an EL0-accessible page
 * fault; kernel/mm/user_access.tkb's linear UserAccessWindow is the only
 * caller of user_access_open/close, so a user dereference outside a window
 * faults instead of succeeding. No logic beyond one PSTATE write each and
 * the opener's ISB.
 * MSR PAN, #imm is spelled as .inst because the assembler runs without a
 * --cpu that names FEAT_PAN (ARMv8.1); the encodings are
 * MSR PAN,#0 = 0xd500409f and MSR PAN,#1 = 0xd500419f. The x86-64
 * (STAC/CLAC) and RISC-V (sstatus.SUM) leaves would take the same names.
 *
 * user_access_pan_enable_asm() -> usize: 1 and PAN set when
 * ID_AA64MMFR1_EL1.PAN (bits 23:20) is nonzero, else 0 with nothing
 * written. Each core calls it for itself (PSTATE is per core). */
    .global user_access_pan_enable_asm
    .type user_access_pan_enable_asm, %function
user_access_pan_enable_asm:
    mrs     x0, id_aa64mmfr1_el1
    ubfx    x0, x0, #20, #4
    cbz     x0, 1f
    .inst   0xd500419f
    mov     x0, #1
1:
    ret
    .size user_access_pan_enable_asm, . - user_access_pan_enable_asm

/* GitHub issue #2106: the ISB makes the accesses of the window use every user
 * descriptor the kernel stored before it. The descriptor writers in
 * kernel/arch/arm64/mm/mmu.tkb end in a DSB; without FEAT_ETS2 a core's own
 * later access may still use the old, invalid result until a context
 * synchronization event, and an EL1 fault here stops the kernel. MSR PAN is
 * no such event. It is here and not after each store: a demand fault or a
 * fork stores descriptors that only EL0 uses, after an ERET, which
 * synchronizes; and an ISB at the store would not help another core. */
    .global user_access_open
    .type user_access_open, %function
user_access_open:
    isb
    .inst   0xd500409f
    ret
    .size user_access_open, . - user_access_open

    .global user_access_close
    .type user_access_close, %function
user_access_close:
    .inst   0xd500419f
    ret
    .size user_access_close, . - user_access_close

/* GitHub issue #2372: user_copy(destination, source, length) -> how many
 * bytes at the end are not known to be copied, 0 when all are. One side is
 * user memory, inside an open window, and another thread may take it away at
 * any instruction here. kernel_ddb_sync_dispatch resumes a data abort on a
 * user address between user_copy_start and user_copy_fault at user_copy_fault, as
 * Linux's exception table does. x2 falls only after the bytes it stops
 * counting are stored; a block of 64 counts whole. A leaf: x30 is intact.
 * An aligned length of 4 or 8 is one load and one store. */
    .global user_copy
    .type user_copy, %function
    .global user_copy_start
user_copy:
user_copy_start:
    cmp     x2, #64
    b.lo    2f
1:  ldp     x3, x4, [x1]
    ldp     x5, x6, [x1, #16]
    ldp     x7, x8, [x1, #32]
    ldp     x9, x10, [x1, #48]
    stp     x3, x4, [x0]
    stp     x5, x6, [x0, #16]
    stp     x7, x8, [x0, #32]
    stp     x9, x10, [x0, #48]
    add     x1, x1, #64
    add     x0, x0, #64
    sub     x2, x2, #64
    cmp     x2, #64
    b.hs    1b
2:  cmp     x2, #8
    b.lo    3f
    ldr     x3, [x1]
    str     x3, [x0]
    add     x1, x1, #8
    add     x0, x0, #8
    sub     x2, x2, #8
    b       2b
3:  cmp     x2, #4
    b.lo    4f
    ldr     w3, [x1]
    str     w3, [x0]
    add     x1, x1, #4
    add     x0, x0, #4
    sub     x2, x2, #4
4:  cbz     x2, 5f
    ldrb    w3, [x1], #1
    strb    w3, [x0], #1
    sub     x2, x2, #1
    b       4b
    .global user_copy_fault
user_copy_fault:
5:  mov     x0, x2
    ret
    .size user_copy, . - user_copy
