/* GitHub issue #1841 slice 25: callers with known registers for
 * kernel/arch/riscv/kernel/user_entry.S's three departures that this harness
 * takes, and the idle stack they leave for (context_check.tkb). */

/* The idle stack. user_entry.S finds it by the kernel's linker names; the
 * stride is one page, and hart 0 stands at boot_stack_top. */
    .section .bss
    .balign 16
context_idle_stack:
    .skip 4096
    .global boot_stack_top
boot_stack_top:
    .global secondary_stack_base
secondary_stack_base:
    .skip 4096
    .global secondary_stack_group_end
secondary_stack_group_end:
context_sp:
    .skip 8                     /* by whether the caller is on the idle stack */

/* The per-core stride, by which user_entry.S divides tp: entry.S's. These are
 * two addresses that far apart, with no stack between them. */
    .global percpu_stack_base
    .set percpu_stack_base, context_idle_stack
    .global percpu_stack_group_end
    .set percpu_stack_group_end, context_idle_stack + 0x10000

    .section .text, "ax"

/* name(word, target): fill s0 to s11, depart, and answer what the resume
 * returned, plus 0x100 when sp or one of the twelve did not come back. */
    .macro CONTEXT_CALLER name, depart, slot
    .balign 4
    .global \name
    .type \name, %function
\name:
    addi    sp, sp, -64
    sw      ra, 0(sp)
    sw      s0, 4(sp)
    sw      s1, 8(sp)
    sw      s2, 12(sp)
    sw      s3, 16(sp)
    sw      s4, 20(sp)
    sw      s5, 24(sp)
    sw      s6, 28(sp)
    sw      s7, 32(sp)
    sw      s8, 36(sp)
    sw      s9, 40(sp)
    sw      s10, 44(sp)
    sw      s11, 48(sp)
    lla     t0, context_sp
    sw      sp, \slot(t0)
    li      s0, 0x5c25a000
    addi    s1, s0, 1
    addi    s2, s0, 2
    addi    s3, s0, 3
    addi    s4, s0, 4
    addi    s5, s0, 5
    addi    s6, s0, 6
    addi    s7, s0, 7
    addi    s8, s0, 8
    addi    s9, s0, 9
    addi    s10, s0, 10
    addi    s11, s0, 11
    call    \depart
    lla     t0, context_sp
    lw      t1, \slot(t0)
    xor     t2, sp, t1
    mv      sp, t1
    li      t0, 0x5c25a000
    .irp    reg, s0, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11
    xor     t1, \reg, t0
    or      t2, t2, t1
    addi    t0, t0, 1
    .endr
    beqz    t2, 1f
    ori     a0, a0, 0x100
1:
    lw      ra, 0(sp)
    lw      s0, 4(sp)
    lw      s1, 8(sp)
    lw      s2, 12(sp)
    lw      s3, 16(sp)
    lw      s4, 20(sp)
    lw      s5, 24(sp)
    lw      s6, 28(sp)
    lw      s7, 32(sp)
    lw      s8, 36(sp)
    lw      s9, 40(sp)
    lw      s10, 44(sp)
    lw      s11, 48(sp)
    addi    sp, sp, 64
    ret
    .size \name, . - \name
    .endm

    CONTEXT_CALLER rv_context_idle, ordinary_depart_idle, 0
    CONTEXT_CALLER rv_context_swap, ordinary_depart_ordinary, 0
    CONTEXT_CALLER rv_context_close, close_depart_idle, 0
    CONTEXT_CALLER rv_context_swap_from_idle, ordinary_depart_ordinary, 4
