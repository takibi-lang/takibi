/* GitHub issue #1841 slice 26: no hart but 0 runs in this image, so there is
 * no root to hand to another one. */
    .section .text, "ax"
    .global kernel_boot_publish_secondary_root
    .type kernel_boot_publish_secondary_root, %function
kernel_boot_publish_secondary_root:
    ret
    .size kernel_boot_publish_secondary_root, . - kernel_boot_publish_secondary_root
