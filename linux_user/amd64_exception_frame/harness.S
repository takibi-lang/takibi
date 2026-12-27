# GitHub issue #2698: the parts of the CPU that a Linux process does not
# have, around the AMD64 entry that `takibi` generates. The object under test
# runs unchanged. This file
#
# - pushes what the CPU pushes on a trap and jumps to a stub, with known
#   values in every register,
# - stands in for `cli`, `swapgs` and an `iretq` to ring 0: each faults in
#   user mode, and the SIGSEGV handler does its work and counts it,
# - keeps every register that the resumed code finds.
#
# What this cannot show: the CPU's own delivery through an IDT, the stack
# switch from the TSS, the interrupt flag and the GS base.

    .set USER_CS, 0x33
    .set USER_SS, 0x2b

    .section .text, "ax"

# void harness_install(void): the SIGSEGV handler.
    .global harness_install
harness_install:
    movq $13, %rax              # rt_sigaction
    movq $11, %rdi              # SIGSEGV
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
harness_fault:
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
    addq $3, 168(%rdx)
    ret
2:  cmpw $0xcf48, (%rax)        # iretq is 48 cf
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
    .quad 0x04000004            # SA_RESTORER | SA_SIGINFO
    .quad harness_restorer
    .quad 0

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
harness_stub:
    .skip 8
harness_interrupted_sp:
    .skip 8
    .balign 16
    .skip 65536
harness_kernel_stack_top:
    .skip 16
    .skip 65536
harness_other_stack_top:
    .skip 16
    .skip 65536
harness_user_stack_top:

    .section .note.GNU-stack,"",@progbits
