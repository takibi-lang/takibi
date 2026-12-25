/* GitHub issue #1563: the entry and the system call of a static riscv32
 * program (Linux rv32 ABI: number in a7, arguments in a0 to a5, the answer in
 * a0). The kernel enters with sp at argc; argv's pointers follow it. */
    .section .text, "ax"
    .global _start
    .type _start, %function
_start:
    mv      a0, sp
    call    program_main
    li      a7, 94              /* exit_group(what program_main returned) */
    ecall
    .size _start, . - _start

/* user_syscall(number, a, b, c), and the same with an address as b */
    .global user_syscall
    .type user_syscall, %function
    .global user_syscall_buffer
    .type user_syscall_buffer, %function
user_syscall:
user_syscall_buffer:
    mv      a7, a0
    mv      a0, a1
    mv      a1, a2
    mv      a2, a3
    ecall
    ret
    .size user_syscall, . - user_syscall
    .size user_syscall_buffer, . - user_syscall_buffer

/* user_syscall6(number, a, b, c, d, e, f) */
    .global user_syscall6
    .type user_syscall6, %function
user_syscall6:
    mv      a7, a0
    mv      a0, a1
    mv      a1, a2
    mv      a2, a3
    mv      a3, a4
    mv      a4, a5
    mv      a5, a6
    ecall
    ret
    .size user_syscall6, . - user_syscall6
