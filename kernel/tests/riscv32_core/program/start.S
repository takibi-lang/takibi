/* GitHub issue #1563: the entry and the system call of a static riscv32
 * program (Linux rv32 ABI: number in a7, arguments in a0 to a5, the answer in
 * a0). The kernel enters with sp at argc; argv's pointers follow it.
 *
 * The program's data is here too, reached by lla. The compiler addresses a
 * global or a string by its absolute address on riscv32 (lui, addi), which a
 * static position-independent file cannot hold, and the kernel maps no other
 * kind. The runner's link refuses such a relocation. */
    .section .text, "ax"
    .global _start
    .type _start, %function
_start:
    lw      a0, 0(sp)           /* argc */
    lw      a1, 4(sp)           /* argv[0] */
    call    program_main
    li      a7, 94              /* exit_group(what program_main returned) */
    ecall
    .size _start, . - _start

/* user_syscall(number, a, b, c) */
    .global user_syscall
    .type user_syscall, %function
user_syscall:
    mv      a7, a0
    mv      a0, a1
    mv      a1, a2
    mv      a2, a3
    ecall
    ret
    .size user_syscall, . - user_syscall

    .macro ADDRESS name, symbol
    .global \name
    .type \name, %function
\name:
    lla     a0, \symbol
    ret
    .size \name, . - \name
    .endm
    ADDRESS program_up, up
    ADDRESS program_key_text, key_text
    ADDRESS program_newline, newline
    ADDRESS program_status, status
    ADDRESS program_termios, termios
    ADDRESS program_key, key

    .section .rodata, "a"
up:         .asciz ": up\n"
key_text:   .asciz ": key "
newline:    .asciz "\n"

    .data
    .balign 4
status:     .word 40

    .bss
    .balign 4
termios:    .skip 36
key:        .skip 4
