/* What core_boot.tkb calls. GitHub issue #1841 slice 26: no hart but 0 runs in this image, so there is
 * no root to hand to another one. */
    .section .text, "ax"
    .global kernel_boot_publish_secondary_root
    .type kernel_boot_publish_secondary_root, %function
kernel_boot_publish_secondary_root:
    ret
    .size kernel_boot_publish_secondary_root, . - kernel_boot_publish_secondary_root

/* GitHub issue #2501: core_stack_descend(sp, low) does to a stack what a
 * recursion without end does: from sp down to low, each step moves sp by 16
 * bytes and stores there. It comes back only when nothing stopped it. */
    .global core_stack_descend
    .type core_stack_descend, %function
core_stack_descend:
    mv      t0, sp
    mv      sp, a0
1:  addi    sp, sp, -16
    sw      zero, 0(sp)
    bgtu    sp, a1, 1b
    mv      sp, t0
    ret
    .size core_stack_descend, . - core_stack_descend
