/* GitHub issue #1628 (stage c): the riscv32 image that links the process core,
 * on the takibi-hardware SoC. link_core_qemu.ld at the address where the boot
 * ROM copies it, behind the Image header the ROM reads (header.S of
 * riscv32_kernel_soc), whose image_bytes ends with .data. The DTB leaves the
 * ROM's mailbox, the RAM's last 4 KiB, out of the memory it names. */
ENTRY(image_head)

SECTIONS {
    . = 0x80000000;
    kernel_image_start = .;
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
    .rodata : ALIGN(16) { *(.rodata .rodata.* .srodata .srodata.*) }
    .data : ALIGN(16) { *(.data .data.* .sdata .sdata.*) }
    . = ALIGN(16);
    image_bytes = . - 0x80000000;
    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(4);
        __bss_end = .;
    }
    .stack (NOLOAD) : ALIGN(0x8000) {
        boot_stack_run_bottom = .;
        . += 0x4000;
        boot_stack_bottom = .;
        . += 0x4000;
        boot_stack_top = . - 16;
        stack_top = boot_stack_top;
        secondary_stack_base = .;
        secondary_stack_run_bottom = .;
        . += 0x4000;
        secondary_stack_bottom = .;
        . += 0x4000;
        secondary_stack_top = . - 16;
        secondary_stack_group_end = .;
        . += 2 * (secondary_stack_group_end - secondary_stack_base);
        percpu_stack_base = .;
        overflow_stack_run_bottom = .;
        . += 0x4000;
        overflow_stack_bottom = .;
        . += 0x4000;
        overflow_stack_top = . - 16;
        irq_stack_run_bottom = .;
        . += 0x4000;
        irq_stack_bottom = .;
        . += 0x4000;
        irq_stack_top = . - 16;
        percpu_stack_group_end = .;
        . += 3 * (percpu_stack_group_end - percpu_stack_base);
        percpu_stack_end = .;
    }
    /* tp is what hart k adds to an address in hart 0's group (#2511). */
    ASSERT(percpu_stack_group_end - percpu_stack_base == riscv_hart_offset_stride,
           "the per-core stack stride must be entry.S's 1 << HART_OFFSET_SHIFT")
    /* GitHub issue #2501: the lowest page of each run is a guard, which
     * mm/mmu.tkb leaves unmapped in the text's megapage and the next one. */
    ASSERT(boot_stack_run_bottom % 0x8000 == 0 &&
           (percpu_stack_end - boot_stack_run_bottom) % 0x8000 == 0,
           "the stack block must be whole 0x8000 runs for the guards")
    ASSERT(((percpu_stack_end - 1) >> 22) <= (kernel_text_start >> 22) + 1,
           "the stacks must end in the text's megapage or the next one")
    /* Harts 1-3 are never released in this image. */
    secondary_stacks = secondary_stack_base;
    . = ALIGN(4096);
    usable_ram_start = .;
    ASSERT(. <= 0x80700000, "less than 1 MiB is left for pages")
}
