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
