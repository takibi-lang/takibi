# GitHub issue #2698: the parts of the CPU that a Linux process does not
# have, around the AMD64 entry that `takibi` generates. The object under test
# runs unchanged. This file
#
# - pushes what the CPU pushes on a trap and jumps to a stub, with known
#   values in every register,
# - stands in for `cli`, `swapgs`, `rdmsr` of IA32_GS_BASE and an `iretq` to
#   ring 0: each faults in user mode, and the SIGSEGV handler does its work
#   and counts it. The two GS bases are two words here, which swapgs exchanges
#   and rdmsr reads (#2761),
# - gives a trap one stack whatever the interrupted code, as the TSS does for
#   an IST vector, and takes the entry's refusal of a stack in use: the write
#   of DR7 faults and ud2 raises SIGILL (#2819),
# - keeps every register that the resumed code finds,
# - delivers a second NMI before an instruction of the handler's return, by
#   single-stepping it (SIGTRAP) or at an instruction that it stands in for,
#   and from the handler itself (#2830). The signals run on a stack of their
#   own: one on the IST stack would overwrite what is under test.
#
# The system call entry (#2710) is reached by a jump that sets rcx and r11
# as `syscall` does, with a GS base of this process's own that names the
# entry's slot; the stand-in for swapgs leaves it in place.
#
# What this cannot show: the CPU's own delivery through an IDT, the stack
# switch from the TSS (harness_ist_trap stands in for it), NMI blocking, what
# `syscall` itself does with the registers and RFLAGS, the interrupt flag and
# the CPU's own GS bases. Nor an instruction of the entry that follows its
# popfq, which ends the single-stepping.

    .set USER_CS, 0x33
    .set USER_SS, 0x2b
    .set KERNEL_CS, 0x10
    .set KERNEL_SS, 0x18
    .set TF, 0x100

    .section .text, "ax"

# void harness_install(void): the handlers of SIGSEGV, SIGILL and SIGTRAP.
    .global harness_install
harness_install:
    movq $131, %rax             # sigaltstack
    leaq harness_signal_stack_t(%rip), %rdi
    xorq %rsi, %rsi
    syscall
    testq %rax, %rax
    jnz harness_die
    movq $13, %rax              # rt_sigaction
    movq $5, %rdi               # SIGTRAP
    leaq harness_step_action(%rip), %rsi
    xorq %rdx, %rdx
    movq $8, %r10
    syscall
    testq %rax, %rax
    jnz harness_die
    movq $13, %rax              # rt_sigaction
    movq $11, %rdi              # SIGSEGV
    leaq harness_action(%rip), %rsi
    xorq %rdx, %rdx
    movq $8, %r10
    syscall
    testq %rax, %rax
    jnz harness_die
    movq $13, %rax
    movq $4, %rdi               # SIGILL
    leaq harness_action(%rip), %rsi
    xorq %rdx, %rdx
    movq $8, %r10
    syscall
    testq %rax, %rax
    jnz harness_die
    ret

harness_restorer:
    movq $15, %rax              # rt_sigreturn
    syscall

# rdx: the ucontext. Its mcontext has rsp at 160, rip at 168, eflags at 176.
# What is stood in for counts as one instruction for the single-stepping,
# and also when it is not single-stepped if the plan asks for that.
harness_fault:
    pushq %rdx
    call harness_stand_in
    popq %rdx
    cmpq $0, harness_step_stand_ins(%rip)
    jne harness_step_event
    testq $TF, 176(%rdx)
    jnz harness_step_event
    ret

# SIGTRAP: the instruction before rip has run.
harness_step:
    testq $TF, 176(%rdx)
    jnz harness_step_event
    ret

# rip in the ucontext is the next instruction. With an NMI due there, write
# the CPU's words at the top of the IST stack and go to the NMI's stub.
harness_step_event:
    cmpq $0, harness_step_queued(%rip)
    je 3f
    cmpq $0, harness_step_left(%rip)
    je 1f
    decq harness_step_left(%rip)
    ret
1:  incq harness_step_fired(%rip)
    movq $1, harness_step_unanswered(%rip)
    decq harness_step_queued(%rip)
    movq harness_step_next(%rip), %rax
    movq %rax, harness_step_left(%rip)
    movq 176(%rdx), %rax        # the interrupted flags: with TF while
    cmpq $0, harness_step_queued(%rip)  # another NMI is due
    jne 2f
    andq $~TF, %rax
2:  leaq harness_ist_stack_top-40(%rip), %rcx
    movq %rax, 16(%rcx)
    movq 168(%rdx), %rax
    movq %rax, 0(%rcx)
    movq $KERNEL_CS, 8(%rcx)
    movq 160(%rdx), %rax
    movq %rax, 24(%rcx)
    movq $KERNEL_SS, 32(%rcx)
    movq %rcx, 160(%rdx)
    movq harness_nmi_stub(%rip), %rax
    movq %rax, 168(%rdx)
    andq $~TF, 176(%rdx)        # delivery clears TF
    ret
3:  andq $~TF, 176(%rdx)
    ret

harness_stand_in:
    movq 168(%rdx), %rax
    cmpb $0xfa, (%rax)          # cli
    jne 1f
    incq harness_cli_seen(%rip)
    addq $1, 168(%rdx)
    ret
1:  cmpw $0x010f, (%rax)        # swapgs is 0f 01 f8
    jne 2f
    cmpb $0xf8, 2(%rax)
    jne 2f
    incq harness_swapgs_seen(%rip)
    movq harness_gs_base(%rip), %rcx
    xchgq %rcx, harness_other_gs_base(%rip)
    movq %rcx, harness_gs_base(%rip)
    addq $3, 168(%rdx)
    ret
2:  cmpw $0x320f, (%rax)        # rdmsr is 0f 32
    jne 3f
    cmpl $0xc0000101, 152(%rdx) # ecx: IA32_GS_BASE alone
    jne harness_die
    movl harness_gs_base(%rip), %ecx
    movq %rcx, 144(%rdx)        # rax
    movl harness_gs_base+4(%rip), %ecx
    movq %rcx, 136(%rdx)        # rdx
    incq harness_rdmsr_seen(%rip)
    addq $2, 168(%rdx)
    ret
3:  cmpw $0x230f, (%rax)        # mov %rax, %dr7 is 0f 23 f8
    jne 4f
    cmpb $0xf8, 2(%rax)
    jne harness_die
    movq 144(%rdx), %rcx        # the value written
    movq %rcx, harness_dr7(%rip)
    addq $3, 168(%rdx)
    ret
4:  cmpw $0x0b0f, (%rax)        # ud2 is 0f 0b
    jne 5f
    incq harness_refused(%rip)
    movq 104(%rdx), %rcx        # rdi and rsi: the second trap's vector and rip
    movq %rcx, harness_refused_vector(%rip)
    movq 112(%rdx), %rcx
    movq %rcx, harness_refused_rip(%rip)
    leaq harness_abandon(%rip), %rcx
    movq %rcx, 168(%rdx)
    ret
5:  cmpw $0xcf48, (%rax)        # iretq is 48 cf
    jne harness_die
    movq 160(%rdx), %rcx        # the five words at the iretq
    testq $3, 8(%rcx)           # a return to ring 3 does not fault here
    jnz harness_die
    movq 0(%rcx), %rax
    movq %rax, 168(%rdx)
    movq 8(%rcx), %rax
    movq %rax, harness_iret_cs(%rip)
    movq 16(%rcx), %rax
    movq %rax, 176(%rdx)
    movq 24(%rcx), %rax
    movq %rax, 160(%rdx)
    movq 32(%rcx), %rax
    movq %rax, harness_iret_ss(%rip)
    incq harness_iret_seen(%rip)
    ret

harness_die:
    movq $1, %rax               # write
    movq $1, %rdi
    leaq harness_die_text(%rip), %rsi
    movq $harness_die_length, %rdx
    syscall
    movq $60, %rax
    movq $99, %rdi
    syscall

    .macro save_caller
    pushq %rbx
    pushq %rbp
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rsp, harness_caller_sp(%rip)
    .endm

# The interrupted code's registers: register n holds 0x1100 + n, in the
# order of the frame's names (rax is 0, r15 is 14).
    .macro load_registers
    movq $0x1100, %rax
    movq $0x1101, %rbx
    movq $0x1102, %rcx
    movq $0x1103, %rdx
    movq $0x1104, %rsi
    movq $0x1105, %rdi
    movq $0x1106, %rbp
    movq $0x1107, %r8
    movq $0x1108, %r9
    movq $0x1109, %r10
    movq $0x110a, %r11
    movq $0x110b, %r12
    movq $0x110c, %r13
    movq $0x110d, %r14
    movq $0x110e, %r15
    .endm

# void harness_trap(stub: usize, cs: usize, error: usize, rflags: usize,
#                   has_error: usize)
# rdi, rsi, rdx, rcx, r8. A trap from user mode starts at the top of the
# kernel stack; a trap from the kernel starts below the interrupted rsp,
# aligned to 16 bytes, as the CPU does.
    .global harness_trap
harness_trap:
    save_caller
    movq %rsi, harness_cs(%rip)
    movq %rdx, harness_error(%rip)
    movq %rcx, harness_rflags(%rip)
    movq %r8, harness_has_error(%rip)
    movq %rdi, harness_stub(%rip)
    # An interrupted stack pointer that is not aligned: it must come back
    # as it was.
    testq $3, %rsi
    jz 1f
    leaq harness_user_stack_top-24(%rip), %rax
    movq %rax, harness_interrupted_sp(%rip)
    leaq harness_kernel_stack_top(%rip), %rsp
    jmp 2f
1:  leaq harness_kernel_stack_top-40(%rip), %rax
    movq %rax, harness_interrupted_sp(%rip)
    andq $-16, %rax
    movq %rax, %rsp
2:  load_registers
    pushq $USER_SS
    pushq harness_interrupted_sp(%rip)
    pushq harness_rflags(%rip)
    pushq harness_cs(%rip)
    pushq $harness_resumed
    cmpq $0, harness_has_error(%rip)
    je 3f
    pushq harness_error(%rip)
3:  pushq harness_rflags(%rip)  # DF and AC as the interrupted code had them
    popfq
    jmpq *harness_stub(%rip)

# void harness_ist_trap(stub: usize, cs: usize, has_error: usize,
#                       outer: usize)
# rdi, rsi, rdx, rcx. As the CPU does for an IST vector: rsp is the top of one
# stack whatever was interrupted, so a second call from the handler of the
# first pushes over it. With outer != 0 this is the call that a refusal
# returns from.
    .global harness_ist_trap
harness_ist_trap:
    save_caller
    testq %rcx, %rcx
    jz 1f
    movq %rsp, harness_outer_sp(%rip)
1:  movq %rdi, harness_stub(%rip)
    movq %rsi, harness_cs(%rip)
    movq %rdx, harness_has_error(%rip)
    leaq harness_kernel_stack_top-40(%rip), %rax
    movq %rax, harness_interrupted_sp(%rip)
    leaq harness_ist_stack_top(%rip), %rsp
    load_registers
    pushq $USER_SS
    pushq harness_interrupted_sp(%rip)
    pushq $2
    pushq harness_cs(%rip)
    pushq $harness_resumed
    cmpq $0, harness_has_error(%rip)
    je 2f
    pushq $0xbeef
2:  jmpq *harness_stub(%rip)

# The handler that the refused trap came from is left for good.
harness_abandon:
    movq harness_outer_sp(%rip), %rsp
    pushq $2                    # DF and AC clear again
    popfq
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbp
    popq %rbx
    ret

# void harness_step_plan(left: usize, next: usize, count: usize,
#                        stand_ins: usize, stub: usize)
# rdi, rsi, rdx, rcx, r8: `count` NMIs through `stub`, the first before
# instruction `left` after harness_step_arm, the second `next` instructions
# after the first. With stand_ins != 0 the instructions counted are only
# those that are stood in for, from now, and nothing is single-stepped.
    .global harness_step_plan
harness_step_plan:
    movq %rdi, harness_step_left(%rip)
    movq %rsi, harness_step_next(%rip)
    movq %rdx, harness_step_queued(%rip)
    movq %rcx, harness_step_stand_ins(%rip)
    movq %r8, harness_nmi_stub(%rip)
    movq $0, harness_step_fired(%rip)
    movq $0, harness_step_unanswered(%rip)
    ret

# void harness_step_arm(void): single-step from the caller on, if an NMI is
# due. void harness_step_disarm(void): no longer.
    .global harness_step_arm
harness_step_arm:
    cmpq $0, harness_step_queued(%rip)
    je 1f
    cmpq $0, harness_step_stand_ins(%rip)
    jne 1f
    pushfq
    orq $TF, (%rsp)
    popfq
1:  ret
    .global harness_step_disarm
harness_step_disarm:
    pushfq
    andq $~TF, (%rsp)
    popfq
    ret

# usize harness_step_fired_count(void): the NMIs delivered by the plan.
# usize harness_step_answer(void): 1 if one of them has had no handler run
# since; a handler run answers it.
    .global harness_step_fired_count
harness_step_fired_count:
    movq harness_step_fired(%rip), %rax
    ret
    .global harness_step_answer
harness_step_answer:
    movq harness_step_unanswered(%rip), %rax
    movq $0, harness_step_unanswered(%rip)
    ret

# void harness_nmi_here(stub: usize): an NMI that interrupts the handler which
# calls this, on the stack of harness_ist_trap.
    .global harness_nmi_here
harness_nmi_here:
    movq %rsp, %rax
    leaq harness_ist_stack_top(%rip), %rsp
    pushq $KERNEL_SS
    pushq %rax
    pushfq
    pushq $KERNEL_CS
    leaq 1f(%rip), %rax
    pushq %rax
    jmpq *%rdi
1:  ret

# usize harness_ist_mark(void): the word that marks that stack.
    .global harness_ist_mark
harness_ist_mark:
    movq harness_ist_stack_top-72(%rip), %rax
    ret

# void harness_fail(void): exit 99.
    .global harness_fail
harness_fail:
    jmp harness_die

# void harness_syscall(slot: usize, number: usize, rflags: usize,
#                      which: usize)
# rdi, rsi, rdx, rcx: enter a system call entry as `syscall` in ring 3 does.
# The kernel stack of the slot is the top of this file's; the program's rsp is
# not aligned and must be neither read nor written by the entry.
    .global harness_syscall
harness_syscall:
    save_caller
    movq %rsi, harness_number(%rip)
    movq %rdx, harness_rflags(%rip)
    movq %rcx, harness_which(%rip)
    movq %rdi, %rsi             # arch_prctl(ARCH_SET_GS, slot)
    movq $0x1001, %rdi
    movq $158, %rax
    syscall
    testq %rax, %rax
    jnz harness_die
    leaq harness_user_stack_top-24(%rip), %rax
    movq %rax, harness_interrupted_sp(%rip)
    movq %rax, %rsp
    movq $0x5e41, -56(%rsp)
    load_registers
    movq harness_number(%rip), %rax
    leaq harness_resumed(%rip), %rcx
    movq harness_rflags(%rip), %r11
    pushq harness_rflags(%rip)  # DF and AC as the program had them
    popfq                       # writes below rsp: the program's own
    cmpq $0, harness_which(%rip)
    jne 1f
    jmp amd64_syscall
1:  jmp amd64_syscall_hooked

# The word below the program's rsp that an entry which used that stack
# would overwrite, at the depth of the seven words of the frame.
    .global harness_user_stack_word
harness_user_stack_word:
    movq harness_interrupted_sp(%rip), %rax
    movq -56(%rax), %rax
    ret
    .global harness_kernel_stack_top_address
harness_kernel_stack_top_address:
    leaq harness_kernel_stack_top(%rip), %rax
    ret

# void harness_restore(frame: usize): exception_restore, from a kernel stack.
    .global harness_restore
harness_restore:
    save_caller
    leaq harness_kernel_stack_top(%rip), %rsp
    call amd64_resume
    jmp harness_die

# Where every frame of this test resumes: keep each register first.
    .global harness_resumed
harness_resumed:
    movq %rax, harness_after+0(%rip)
    movq %rbx, harness_after+8(%rip)
    movq %rcx, harness_after+16(%rip)
    movq %rdx, harness_after+24(%rip)
    movq %rsi, harness_after+32(%rip)
    movq %rdi, harness_after+40(%rip)
    movq %rbp, harness_after+48(%rip)
    movq %r8, harness_after+56(%rip)
    movq %r9, harness_after+64(%rip)
    movq %r10, harness_after+72(%rip)
    movq %r11, harness_after+80(%rip)
    movq %r12, harness_after+88(%rip)
    movq %r13, harness_after+96(%rip)
    movq %r14, harness_after+104(%rip)
    movq %r15, harness_after+112(%rip)
    movq %rsp, harness_after+120(%rip)
    pushfq
    popq harness_after+128(%rip)
    movq harness_caller_sp(%rip), %rsp
    pushq $2                    # DF and AC clear again
    popfq
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbp
    popq %rbx
    ret

# usize harness_word(i: usize): the registers found at harness_resumed (0 to
# 14 in the frame's order, 15 rsp, 16 rflags), then the counts.
    .global harness_word
harness_word:
    leaq harness_after(%rip), %rax
    movq (%rax,%rdi,8), %rax
    ret

    .global harness_reset
harness_reset:
    movq $0, harness_cli_seen(%rip)
    movq $0, harness_swapgs_seen(%rip)
    movq $0, harness_iret_seen(%rip)
    movq $0, harness_iret_cs(%rip)
    movq $0, harness_iret_ss(%rip)
    movq $0, harness_rdmsr_seen(%rip)
    movq $0, harness_refused(%rip)
    movq $0, harness_refused_vector(%rip)
    movq $0, harness_refused_rip(%rip)
    movq $0, harness_dr7(%rip)
    ret

# void harness_set_gs(base: usize, other: usize): IA32_GS_BASE and
# IA32_KERNEL_GS_BASE as the stand-ins see them.
    .global harness_set_gs
harness_set_gs:
    movq %rdi, harness_gs_base(%rip)
    movq %rsi, harness_other_gs_base(%rip)
    ret

# The first stub of one of the two entries.
    .global harness_entry
harness_entry:
    leaq amd64_entry(%rip), %rax
    testq %rdi, %rdi
    jz 1f
    leaq amd64_hooked(%rip), %rax
1:  ret

# The addresses that the Takibi side compares with.
    .global harness_resumed_address
harness_resumed_address:
    leaq harness_resumed(%rip), %rax
    ret
    .global harness_interrupted_address
harness_interrupted_address:
    movq harness_interrupted_sp(%rip), %rax
    ret
    .global harness_kernel_stack_address
harness_kernel_stack_address:
    leaq harness_kernel_stack_top(%rip), %rax
    ret
# A frame on a second kernel stack, with room below it.
    .global harness_other_frame
harness_other_frame:
    leaq harness_other_stack_top-192(%rip), %rax
    ret

    .section .rodata
harness_die_text:
    .ascii "FAIL: a fault that the harness does not stand in for\r\n"
    .set harness_die_length, . - harness_die_text

    .section .data
    .balign 8
harness_action:
    .quad harness_fault
    .quad 0x0c000004            # SA_ONSTACK | SA_RESTORER | SA_SIGINFO
    .quad harness_restorer
    .quad 0
harness_step_action:
    .quad harness_step
    .quad 0x0c000004
    .quad harness_restorer
    .quad 0
harness_signal_stack_t:
    .quad harness_signal_stack
    .quad 0                     # flags
    .quad 65536

    .section .bss
    .balign 16
harness_after:
    .skip 17 * 8
harness_cli_seen:
    .skip 8                     # harness_word(17)
harness_swapgs_seen:
    .skip 8                     # 18
harness_iret_seen:
    .skip 8                     # 19
harness_iret_cs:
    .skip 8                     # 20
harness_iret_ss:
    .skip 8                     # 21
harness_rdmsr_seen:
    .skip 8                     # 22
harness_gs_base:
    .skip 8                     # 23
harness_other_gs_base:
    .skip 8                     # 24
harness_refused:
    .skip 8                     # 25
harness_refused_vector:
    .skip 8                     # 26
harness_refused_rip:
    .skip 8                     # 27
harness_dr7:
    .skip 8                     # 28
harness_outer_sp:
    .skip 8
harness_caller_sp:
    .skip 8
harness_cs:
    .skip 8
harness_error:
    .skip 8
harness_rflags:
    .skip 8
harness_has_error:
    .skip 8
harness_number:
    .skip 8
harness_which:
    .skip 8
harness_stub:
    .skip 8
harness_interrupted_sp:
    .skip 8
harness_step_left:
    .skip 8
harness_step_next:
    .skip 8
harness_step_queued:
    .skip 8
harness_step_stand_ins:
    .skip 8
harness_step_fired:
    .skip 8
harness_step_unanswered:
    .skip 8
harness_nmi_stub:
    .skip 8
    .balign 16
harness_signal_stack:
    .skip 65536
    .skip 65536
harness_kernel_stack_top:
    .skip 16
    .skip 65536
harness_other_stack_top:
    .skip 16
    .skip 65536
harness_user_stack_top:
    .skip 16
    .skip 65536
harness_ist_stack_top:

    .section .note.GNU-stack,"",@progbits
