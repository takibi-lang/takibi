/* GitHub issue #1671: riscv32 kernel image layout on QEMU virt. The boot
 * ROM occupies RAM from 0x80000000 and mrets to 0x80200000 (D58). QEMU
 * runs with -m 8M like the takibi-hardware SoC and puts the DTB near the
 * top of that RAM, so the image must end well below 0x80800000. */
ENTRY(_start)

SECTIONS {
    . = 0x80200000;
    /* mm/mmu.tkb maps [kernel_text_start, kernel_text_end) read-execute
     * and the rest of RAM never executable. */
    kernel_text_start = .;
    .text : {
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
    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(4);
        __bss_end = .;
    }
    . = ALIGN(16);
    . += 0x4000;
    stack_top = .;
    /* Harts 1-3 (#1671 slice d): 4 KiB each; hart N's top is
     * secondary_stacks + N * 4096. */
    . += 0x3000;
    secondary_stacks = stack_top;
    /* No guarded stack (#2501): these have no 0x8000 runs. */
    boot_stack_run_bottom = .;
    percpu_stack_end = .;
    ASSERT(. <= 0x80700000, "kernel image too large for -m 8M")
}
