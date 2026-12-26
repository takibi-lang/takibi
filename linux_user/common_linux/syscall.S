    .text

    .global linux_write
linux_write:
    mov $1, %rax
    syscall
    ret

    // GitHub issue #882: linux_syscall(nr, a0, a1, a2, a3), for the
    // fixtures that compare against the host kernel itself.
    .global linux_syscall
linux_syscall:
    mov %rdi, %rax
    mov %rsi, %rdi
    mov %rdx, %rsi
    mov %rcx, %rdx
    mov %r8, %r10
    syscall
    ret

    // GitHub issue #2517: linux_alignment_check(on) sets or clears the
    // processor's alignment check (EFLAGS.AC). While it is on, a misaligned
    // load or store ends the program with SIGBUS.
    .global linux_alignment_check
linux_alignment_check:
    pushfq
    andq $~0x40000, (%rsp)
    test %rdi, %rdi
    jz 1f
    orq $0x40000, (%rsp)
1:  popfq
    ret

    .global linux_exit_asm
linux_exit_asm:
    mov $60, %rax
    syscall

.Lexit_halt:
    hlt
    jmp .Lexit_halt

    .section .note.GNU-stack,"",@progbits
