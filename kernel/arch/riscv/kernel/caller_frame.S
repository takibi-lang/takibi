/* SPDX-License-Identifier: MIT
 *
 * The caller's frame pointer and stack pointer, for the irqsoff tracer
 * (kernel/kernel/profile_session.tkb is the only kernel caller). The
 * riscv32 counterpart of kernel/arch/arm64/kernel/caller_frame.S
 * (GitHub issues #811, #1890), assembly for the same reason: no .tkb code
 * can name s0 or sp.
 *
 * Both are leaf functions that never touch s0 or sp, so the values they
 * return are the CALLER's: s0 is its frame pointer under LLVM's
 * frame-pointer=all (the CFA; the record sits below it, ra at s0-4 and the
 * caller's s0 at s0-8, as frame_record.tkb names it), and sp bounds the
 * walk to the current kernel stack. The walk and its bounds stay in .tkb.
 */

    .section .text, "ax"

/* caller_frame_address_asm() -> usize: the caller's s0. */
    .balign 4
    .globl caller_frame_address_asm
    .type caller_frame_address_asm, @function
caller_frame_address_asm:
    mv    a0, s0
    ret

/* caller_stack_address_asm() -> usize: the caller's sp. */
    .balign 4
    .globl caller_stack_address_asm
    .type caller_stack_address_asm, @function
caller_stack_address_asm:
    mv    a0, sp
    ret
