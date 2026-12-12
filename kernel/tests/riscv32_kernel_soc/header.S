/* GitHub issue #1628 (W1): the RISC-V Image header that puts the riscv32
 * kernel harness on the takibi-hardware SoC (soc_i9). That SoC's boot ROM
 * (sw/linux/boot/boot.S there) copies image_size bytes from the flash
 * window to 0x80000000 and mrets there in S-mode with a0 = hartid and
 * a1 = the DTB, so the image's first bytes must be this header, and its
 * first instruction jumps to kernel/arch/riscv/boot/entry.S's _start,
 * which runs unchanged. Only the fields that ROM and the Image format need
 * are filled in, as in kernel/tests/riscv32_bare/start_soc_i9.S.
 *
 * D58 form gap: that ROM keeps an M-mode SBI handler resident; D58 wants
 * nothing resident in M-mode. The harness never calls it, so the run is
 * the same; takibi-hardware#37's reduced ROM closes the gap. */
    .section .text.head, "ax"
    .globl image_head
image_head:
    j       _start
    .word   0
    .dword  0                    /* text_offset */
    .word   image_bytes          /* image_size, low word (link_soc_i9.ld) */
    .word   0
    .dword  0                    /* flags */
    .word   2                    /* version */
    .word   0
    .dword  0
    .ascii  "RISCV\0\0\0"
    .ascii  "RSC\x05"
    .word   0
