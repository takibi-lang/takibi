/* GitHub issue #1563: the page that a signal handler returns to. rv32's struct
 * sigaction has no sa_restorer; Linux points ra at two instructions of its
 * vDSO, and this kernel at the same two at the start of this page, which every
 * process has at the user window's last page, read-execute
 * (kernel/arch/riscv/mm/user_pte.tkb, user_sigreturn_leaf). It is a whole page
 * of the kernel's text, so nothing else of the kernel can be read through it,
 * and the kernel's own map cannot write it. 0 is an illegal instruction. */
    .section .text.user_sigreturn, "ax"
    .balign 4096
    .global riscv_user_sigreturn_page
riscv_user_sigreturn_page:
    li      a7, 139             /* rt_sigreturn */
    ecall
    .zero   4096 - (. - riscv_user_sigreturn_page)
