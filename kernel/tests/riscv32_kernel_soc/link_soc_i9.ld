/* GitHub issue #1628 (W1): the riscv32 kernel harness image on the
 * takibi-hardware SoC. RAM is 8 MiB at 0x80000000 and the boot ROM loads
 * the image there (soc_map's kernel_load); header.S comes first. The ROM
 * copies image_bytes, up to the end of .data; .bss is cleared by entry.S.
 * The top 4 KiB of RAM is the ROM's mailbox. Symbols match
 * kernel/arch/riscv/boot/link_qemu.ld, which entry.S relies on. */
ENTRY(image_head)

SECTIONS {
    . = 0x80000000;
    /* mm/mmu.tkb maps [kernel_text_start, kernel_text_end) read-execute
     * and the rest of RAM never executable. */
    kernel_text_start = .;
    .text : {
        KEEP(*(.text.head))
        KEEP(*(.text.boot))
        *(.text .text.*)
    }
    . = ALIGN(4096);
    kernel_text_end = .;
    ASSERT((kernel_text_start & 0xFFF) == 0 &&
           ((kernel_text_end - 1) >> 22) == (kernel_text_start >> 22),
           "kernel text must start on a page and lie in one 4 MiB megapage")
    .rodata : ALIGN(16) {
        *(.rodata .rodata.* .srodata .srodata.*)
    }
    .data : ALIGN(16) {
        *(.data .data.* .sdata .sdata.*)
    }
    . = ALIGN(16);
    image_bytes = . - 0x80000000;
    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(4);
        __bss_end = .;
    }
    . = ALIGN(16);
    . += 0x4000;
    stack_top = .;
    /* entry.S's secondary harts; the SoC run has one hart. */
    . += 0x3000;
    secondary_stacks = stack_top;
    /* No guarded stack (#2501): these have no 0x8000 runs. */
    boot_stack_run_bottom = .;
    percpu_stack_end = .;
    ASSERT(. <= 0x807FF000, "kernel image reaches the ROM mailbox")
}
