/* GitHub issue #1553: image layout for the bare-metal riscv32 programs.
 * QEMU virt's RAM starts at 0x80000000 and -bios none jumps there. No
 * .bss clearing in start.S: QEMU's RAM is zero at reset. */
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
    .bss (NOLOAD) : ALIGN(16) {
        *(.bss .bss.* .sbss .sbss.* COMMON)
    }
    . = ALIGN(16);
    . += 0x4000;
    stack_top = .;
}
