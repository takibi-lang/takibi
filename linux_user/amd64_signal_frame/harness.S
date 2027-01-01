# GitHub issue #2711: what amd64_signal_frame.tkb needs of the host kernel,
# with every register in a known place. h_capture takes a signal that Linux
# x86-64 frames; h_sigreturn gives Linux a frame to take back.

    .set SYS_RT_SIGACTION, 13
    .set SYS_RT_SIGRETURN, 15
    .set SYS_GETPID, 39
    .set SYS_FORK, 57
    .set SYS_EXIT, 60
    .set SYS_WAIT4, 61
    .set SYS_KILL, 62
    .set SYS_PRCTL, 157
    .set SIGUSR1, 10
    .set H_IMAGE_BYTES, 1536

    .macro save_caller
    pushq %rbx
    pushq %rbp
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rsp, h_saved_rsp(%rip)
    .endm

    .macro restore_caller
    movq h_saved_rsp(%rip), %rsp
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbp
    popq %rbx
    .endm

# h_words, by index.
    .set W_LANDED_RSP, 15
    .set W_LANDED_RFLAGS, 16
    .set W_LANDED_XMM0, 17
    .set W_LANDED_MXCSR, 18
    .set W_INTERRUPTED_RSP, 20
    .set W_HANDLER_RSP, 21
    .set W_HANDLER_RDI, 22
    .set W_HANDLER_RSI, 23
    .set W_HANDLER_RDX, 24
    .set W_HANDLER_RAX, 25
    .set W_RESTORER, 26
    .set W_MAGIC2, 27
    .set W_RIP, 28
    .set W_RFLAGS, 29
    .set W_CS, 30
    .set W_SS, 31
    .set W_PID, 32
    .set W_COUNT, 33

    .section .text, "ax"

# void h_capture(void): raise SIGUSR1 with known registers. The handler keeps
# 440 bytes of its frame and the first 576 of the area that the sigcontext
# points to.
    .global h_capture
h_capture:
    save_caller
    movq $SYS_RT_SIGACTION, %rax
    movq $SIGUSR1, %rdi
    leaq h_action(%rip), %rsi
    xorq %rdx, %rdx
    movq $8, %r10
    syscall
    testq %rax, %rax
    jnz h_die
    leaq h_restorer(%rip), %rax
    movq %rax, h_words+8*W_RESTORER(%rip)
    movq $SYS_GETPID, %rax
    syscall
    movq %rax, h_words+8*W_PID(%rip)
    xorq %rax, %rax
    movw %cs, %ax
    movq %rax, h_words+8*W_CS(%rip)
    movw %ss, %ax
    movq %rax, h_words+8*W_SS(%rip)
    leaq h_capture_return(%rip), %rax
    movq %rax, h_words+8*W_RIP(%rip)
    movdqu h_pattern(%rip), %xmm0
    ldmxcsr h_capture_mxcsr(%rip)
    movq $0x1101, %rbx
    movq $0x1103, %rdx
    movq $0x1106, %rbp
    movq $0x1107, %r8
    movq $0x1108, %r9
    movq $0x1109, %r10
    movq $0x110b, %r12
    movq $0x110c, %r13
    movq $0x110d, %r14
    movq $0x110e, %r15
    movq h_words+8*W_PID(%rip), %rdi
    movq $SIGUSR1, %rsi
    movq $SYS_KILL, %rax
    movq %rsp, h_words+8*W_INTERRUPTED_RSP(%rip)
    stc
    pushfq
    popq h_words+8*W_RFLAGS(%rip)
    syscall
h_capture_return:
    ldmxcsr h_default_mxcsr(%rip)
    restore_caller
    ret

h_handler:
    movq %rsp, h_words+8*W_HANDLER_RSP(%rip)
    movq %rdi, h_words+8*W_HANDLER_RDI(%rip)
    movq %rsi, h_words+8*W_HANDLER_RSI(%rip)
    movq %rdx, h_words+8*W_HANDLER_RDX(%rip)
    movq %rax, h_words+8*W_HANDLER_RAX(%rip)
    leaq h_frame_kept(%rip), %rdi
    movq %rsp, %rsi
    movq $440, %rcx
    rep movsb
    movq 232(%rsp), %rdx        # sigcontext.fpstate
    leaq h_area_kept(%rip), %rdi
    movq %rdx, %rsi
    movq $576, %rcx
    rep movsb
    movl 480(%rdx), %eax        # xstate_size of the software bytes
    cmpl $65536, %eax
    jae 1f
    movl (%rdx,%rax), %eax
    movq %rax, h_words+8*W_MAGIC2(%rip)
1:  ret

h_restorer:
    movq $SYS_RT_SIGRETURN, %rax
    syscall

# void h_sigreturn(size_t frame): call rt_sigreturn as a handler's restorer
# does for the frame at `frame`. A frame whose rip is h_landed comes back
# here; a refused one ends the process. xmm0 is left nonzero, so that a
# restore which initializes it is told from one which does not touch it.
    .global h_sigreturn
h_sigreturn:
    save_caller
    movdqu h_stale(%rip), %xmm0
    ldmxcsr h_default_mxcsr(%rip)
    pushq $2
    popfq
    leaq 8(%rdi), %rsp
    movq $SYS_RT_SIGRETURN, %rax
    syscall
    ud2

h_landed:
    movq %rax, h_words+8*0(%rip)
    movq %rbx, h_words+8*1(%rip)
    movq %rcx, h_words+8*2(%rip)
    movq %rdx, h_words+8*3(%rip)
    movq %rsi, h_words+8*4(%rip)
    movq %rdi, h_words+8*5(%rip)
    movq %rbp, h_words+8*6(%rip)
    movq %r8, h_words+8*7(%rip)
    movq %r9, h_words+8*8(%rip)
    movq %r10, h_words+8*9(%rip)
    movq %r11, h_words+8*10(%rip)
    movq %r12, h_words+8*11(%rip)
    movq %r13, h_words+8*12(%rip)
    movq %r14, h_words+8*13(%rip)
    movq %r15, h_words+8*14(%rip)
    movq %rsp, h_words+8*W_LANDED_RSP(%rip)
    leaq h_landing_stack_top(%rip), %rsp
    pushfq
    popq h_words+8*W_LANDED_RFLAGS(%rip)
    movq %xmm0, h_words+8*W_LANDED_XMM0(%rip)
    stmxcsr h_words+8*W_LANDED_MXCSR(%rip)
    pushq $2
    popfq
    ldmxcsr h_default_mxcsr(%rip)
    restore_caller
    ret

# usize h_captured(usize which, usize i): a byte that the handler kept.
    .global h_captured
h_captured:
    leaq h_frame_kept(%rip), %rax
    movq $440, %rcx
    testq %rdi, %rdi
    jz 1f
    leaq h_area_kept(%rip), %rax
    movq $576, %rcx
1:  cmpq %rcx, %rsi
    jae h_die
    movzbq (%rax,%rsi), %rax
    ret

# usize h_image_address(void): the memory that rt_sigreturn is given, 64-byte
# aligned.
    .global h_image_address
h_image_address:
    leaq h_image(%rip), %rax
    ret

# void h_image_put(usize i, usize byte)
    .global h_image_put
h_image_put:
    cmpq $H_IMAGE_BYTES, %rdi
    jae h_die
    leaq h_image(%rip), %rax
    movb %sil, (%rax,%rdi)
    ret

    .global h_landed_address
h_landed_address:
    leaq h_landed(%rip), %rax
    ret

# usize h_word(usize i): i below W_COUNT.
    .global h_word
h_word:
    xorq %rax, %rax
    cmpq $W_COUNT, %rdi
    jae 1f
    leaq h_words(%rip), %rax
    movq (%rax,%rdi,8), %rax
1:  ret

# usize h_fork(void): the child's process id, 0 in the child. The child makes
# no core file.
    .global h_fork
h_fork:
    movq $SYS_FORK, %rax
    syscall
    testq %rax, %rax
    js h_die
    jnz 1f
    movq $SYS_PRCTL, %rax
    movq $4, %rdi               # PR_SET_DUMPABLE
    xorq %rsi, %rsi
    syscall
    xorq %rax, %rax
1:  ret

# usize h_wait(usize pid): the child's wait status.
    .global h_wait
h_wait:
    leaq h_status(%rip), %rsi
    xorq %rdx, %rdx
    xorq %r10, %r10
    movq $SYS_WAIT4, %rax
    syscall
    cmpq %rdi, %rax
    jne h_die
    movl h_status(%rip), %eax
    ret

    .global h_exit
h_exit:
    movq $SYS_EXIT, %rax
    syscall

h_die:
    movq $1, %rax               # write
    movq $1, %rdi
    leaq h_die_text(%rip), %rsi
    movq $h_die_length, %rdx
    syscall
    movq $SYS_EXIT, %rax
    movq $99, %rdi
    syscall

    .section .rodata
h_die_text:
    .ascii "FAIL: a system call of the harness failed\r\n"
    .set h_die_length, . - h_die_text

    .section .data
    .balign 16
h_pattern:
    .quad 0x1716151413121110, 0x1f1e1d1c1b1a1918
h_stale:
    .quad 0x5555555555555555, 0x5555555555555555
h_capture_mxcsr:
    .long 0x3f80
h_default_mxcsr:
    .long 0x1f80
    .balign 8
h_action:
    .quad h_handler
    .quad 0x04000004            # SA_RESTORER | SA_SIGINFO
    .quad h_restorer
    .quad 0

    .section .bss
    .balign 16
h_words:
    .skip W_COUNT * 8
h_saved_rsp:
    .skip 8
h_frame_kept:
    .skip 440
h_area_kept:
    .skip 576
    .balign 64
h_image:
    .skip H_IMAGE_BYTES
h_status:
    .skip 8
    .balign 16
    .skip 4096
h_landing_stack_top:

    .section .note.GNU-stack,"",@progbits
