/* GitHub issue #1553: entry of hello on the takibi-hardware SoC. Its boot
 * ROM (sw/linux/boot/boot.S there) copies image_size bytes, read from a
 * RISC-V Linux Image header, from flash to RAM_BASE and mrets here in
 * S-mode with a0 = hart id. The header is only as complete as that ROM
 * and the Image format need: a jump over it, image_size, and the magics.
 * RAM is not cleared by the ROM, so .bss is zeroed here. */
    .section .text.boot, "ax"
    .globl _start
_start:
    j       entry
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
entry:
    bnez    a0, park
    la      sp, stack_top
    la      t0, bss_start
    la      t1, bss_end
1:  bgeu    t0, t1, 2f
    sw      zero, 0(t0)
    addi    t0, t0, 4
    j       1b
2:  call    main
park:
    wfi
    j       park
