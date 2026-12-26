/* GitHub issue #1841 slice 1: the riscv32 user-access window leaves that
 * kernel/arch/riscv/kernel/user_access_extern.tkb declares. sstatus.SUM
 * (bit 18) is the window: clear, an S-mode access to a U page faults, as
 * PAN set does on AArch64. Leaves: each returns to its caller. */
    .section .text
    .equ SSTATUS_SUM, 0x40000

/* Clear SUM and return 1: S-mode always has the bit, so unlike AArch64's
 * FEAT_PAN probe there is no unsupported case. sstatus is per hart. */
    .global user_access_pan_enable_asm
    .type user_access_pan_enable_asm, %function
user_access_pan_enable_asm:
    li      t0, SSTATUS_SUM
    csrc    sstatus, t0
    li      a0, 1
    ret
    .size user_access_pan_enable_asm, . - user_access_pan_enable_asm

    .global user_access_open
    .type user_access_open, %function
user_access_open:
    li      t0, SSTATUS_SUM
    csrs    sstatus, t0
    ret
    .size user_access_open, . - user_access_open

    .global user_access_close
    .type user_access_close, %function
user_access_close:
    li      t0, SSTATUS_SUM
    csrc    sstatus, t0
    ret
    .size user_access_close, . - user_access_close

/* GitHub issue #2372: user_copy(destination, source, length) -> how many
 * bytes at the end are not known to be copied, 0 when all are; the AArch64
 * leaf in kernel/arch/arm64/kernel/user_entry.S says what it is for. A word
 * at a time when both addresses are aligned: the hart has no misaligned
 * access. riscv_trap_exception resumes a page fault here at user_copy_fault. */
    .global user_copy
    .type user_copy, %function
    .global user_copy_start
user_copy:
user_copy_start:
    or      t0, a0, a1
    andi    t0, t0, 3
    bnez    t0, 2f
    li      t1, 4
1:  bltu    a2, t1, 2f
    lw      t2, 0(a1)
    sw      t2, 0(a0)
    addi    a1, a1, 4
    addi    a0, a0, 4
    addi    a2, a2, -4
    j       1b
2:  beqz    a2, 3f
    lbu     t2, 0(a1)
    sb      t2, 0(a0)
    addi    a1, a1, 1
    addi    a0, a0, 1
    addi    a2, a2, -1
    j       2b
    .global user_copy_fault
user_copy_fault:
3:  mv      a0, a2
    ret
    .size user_copy, . - user_copy
