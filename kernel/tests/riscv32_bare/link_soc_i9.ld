/* GitHub issue #1553: hello on the takibi-hardware SoC. RAM_BASE and
 * KERNEL_LOAD are both 0x80000000 there (soc_map); image_bytes is what the
 * boot ROM copies, up to the end of .data. .bss and the stack follow,
 * cleared by start_soc_i9.S. The top 4 KiB of the 8 MiB RAM is the ROM's
 * mailbox and is far above this image. */
ENTRY(_start)

SECTIONS {
    . = 0x80000000;
    .text : {
        KEEP(*(.text.boot))
        *(.text .text.*)
    }
    .rodata : ALIGN(16) {
        *(.rodata .rodata.* .srodata .srodata.*)
    }
    .data : ALIGN(16) {
        *(.data .data.* .sdata .sdata.*)
    }
    . = ALIGN(16);
    image_end = .;
    image_bytes = image_end - 0x80000000;
    .bss (NOLOAD) : ALIGN(16) {
        bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(4);
        bss_end = .;
    }
    . = ALIGN(16);
    . += 0x4000;
    stack_top = .;
}
