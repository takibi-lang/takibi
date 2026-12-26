/* GitHub issue #1563: what family.tkb cannot say in Takibi: a system call with
 * a known word in every register, and a signal handler that overwrites every
 * register it may. Both leave what they saw in signal_area, whose word offsets
 * family.tkb repeats. GitHub issues #2063, #2064: also a system call without a
 * stack, and one between a load-reserved and its store. */
    .equ AREA_COUNT, 0          /* handler runs */
    .equ AREA_SPOIL, 4          /* a word for the frame's end record, or 0 */
    .equ AREA_ENTRY, 8          /* a0, a1, a2, sp and ra at the handler */
    .equ AREA_SP, 28            /* sp at the call */
    .equ AREA_AFTER, 32         /* word n: register n after the call */
    .equ AREA_FRAME, 160        /* the 944 bytes at the handler's sp */
    .equ FRAME_BYTES, 944
    .equ FRAME_END_MAGIC, 936
    .equ SAVED, 64

    .bss
    .balign 4
    .global signal_area
signal_area:
    .zero AREA_FRAME + FRAME_BYTES

    .macro KEPT op
    .set at, 0
    .irp reg, ra, gp, tp, s0, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10, s11
    \op     \reg, at(sp)
    .set at, at + 4
    .endr
    .endm

    .section .text, "ax"
/* signal_registers(number, pid): kill(pid, number) with 0x5A000000 + n * 0x101
 * in register n, but sp, a0, a1 and a7. The answer is kill's. */
    .global signal_registers
    .type signal_registers, %function
signal_registers:
    addi    sp, sp, -SAVED
    KEPT    sw
    lla     t0, signal_area
    sw      sp, AREA_SP(t0)
    mv      t1, a0
    mv      a0, a1
    mv      a1, t1
    .irp n, 1, 3, 4, 5, 6, 7, 8, 9, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
    li      x\n, 0x5A000000 + \n * 0x101
    .endr
    li      a7, 129
    ecall
    .global signal_registers_back
signal_registers_back:
    bnez    a0, 1f
    lla     a0, signal_area
    .irp n, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
    sw      x\n, AREA_AFTER + 4 * \n(a0)
    .endr
    lw      sp, AREA_SP(a0)
    li      a0, 0
1:  KEPT    lw
    addi    sp, sp, SAVED
    ret
    .size signal_registers, . - signal_registers

/* The handler. It returns through ra. */
    .global signal_handler
    .type signal_handler, %function
signal_handler:
    lla     t0, signal_area
    sw      a0, AREA_ENTRY(t0)
    sw      a1, AREA_ENTRY + 4(t0)
    sw      a2, AREA_ENTRY + 8(t0)
    sw      sp, AREA_ENTRY + 12(t0)
    sw      ra, AREA_ENTRY + 16(t0)
    addi    t1, t0, AREA_FRAME
    mv      t2, sp
    addi    t3, sp, FRAME_BYTES
1:  lw      t4, 0(t2)
    sw      t4, 0(t1)
    addi    t1, t1, 4
    addi    t2, t2, 4
    bne     t2, t3, 1b
    lw      t1, AREA_COUNT(t0)
    addi    t1, t1, 1
    sw      t1, AREA_COUNT(t0)
    lw      t1, AREA_SPOIL(t0)
    beqz    t1, 2f
    sw      t1, FRAME_END_MAGIC(sp)
2:
    .irp n, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
    li      x\n, 0x33333333
    .endr
    ret
    .size signal_handler, . - signal_handler

/* A handler that returns through a copy of its frame at an odd address, for
 * GitHub issue #2531: the kernel reads the whole frame there. */
    .global signal_handler_odd
    .type signal_handler_odd, %function
signal_handler_odd:
    lla     t0, signal_area
    lw      t1, AREA_COUNT(t0)
    addi    t1, t1, 1
    sw      t1, AREA_COUNT(t0)
    mv      t2, sp
    addi    t3, sp, FRAME_BYTES
    addi    sp, sp, -(FRAME_BYTES + 16) + 1
    mv      t1, sp
1:  lbu     t4, 0(t2)
    sb      t4, 0(t1)
    addi    t1, t1, 1
    addi    t2, t2, 1
    bne     t2, t3, 1b
    li      a7, 139
    ecall
    unimp
    .size signal_handler_odd, . - signal_handler_odd

/* call_without_stack(seen, offset): getpid with sp 0 and `offset` in tp, which
 * is where the kernel keeps its own hart's offset. seen[0] and seen[1] are sp and tp
 * after the call. The answer is getpid's. */
    .global call_without_stack
    .type call_without_stack, %function
call_without_stack:
    mv      t0, sp
    mv      t1, tp
    mv      t2, a0
    mv      tp, a1
    li      sp, 0
    li      a7, 172
    ecall
    sw      sp, 0(t2)
    sw      tp, 4(t2)
    mv      sp, t0
    mv      tp, t1
    ret
    .size call_without_stack, . - call_without_stack

/* reservation_after_call(word): adds 1 to the word with LR and SC, and calls
 * getpid between the two. 0 when the store was done. */
    .global reservation_after_call
    .type reservation_after_call, %function
reservation_after_call:
    mv      t0, a0
    li      a7, 172
    lr.w    t1, (t0)
    addi    t1, t1, 1
    ecall
    sc.w    a0, t1, (t0)
    ret
    .size reservation_after_call, . - reservation_after_call

/* thread_clone(flags, stack, ptid, tls, ctid, argument): clone(2) for a thread
 * (GitHub issue #2373), as a C library's. The thread runs thread_run(argument,
 * tp) on its own stack and exits with what that returns. Weak, for family.tkb,
 * which is linked with this file and makes no thread. */
    .weak   thread_run
    .global thread_clone
    .type thread_clone, %function
thread_clone:
    mv      t0, a5
    li      a7, 220
    ecall
    bnez    a0, 1f
    mv      a0, t0
    mv      a1, tp
    call    thread_run
    li      a7, 93
    ecall
1:  ret
    .size thread_clone, . - thread_clone
