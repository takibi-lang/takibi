/* GitHub issue #1841 slice 26: the riscv32 image that links the process core,
 * on QEMU virt with the board's 8 MiB. The stack block has the shape
 * kernel/arch/arm64/boot/link_qemu.ld gives it: 0x8000-aligned runs, the live
 * stack in the upper half, the top 16 bytes for the stack's preempt word. */
ENTRY(_start)

SECTIONS {
    . = 0x80200000;
    kernel_image_start = .;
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
    .rodata : ALIGN(16) { *(.rodata .rodata.* .srodata .srodata.*) }
    .data : ALIGN(16) { *(.data .data.* .sdata .sdata.*) }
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
    /* The stand-in framebuffer (fb_standin.tkb): a page of registers, then the
     * 153600 bytes of pixels in whole pages. A process maps those pages, so
     * nothing else may lie in them. */
    .framebuffer (NOLOAD) : ALIGN(4096) {
        fb_standin_registers = .;
        . += 0x1000;
        fb_standin_pixels = .;
        . += 0x26000;
        fb_standin_end = .;
    }
    /* Harts 1-3 are never released in this image. */
    secondary_stacks = secondary_stack_base;
    . = ALIGN(4096);
    usable_ram_start = .;
    ASSERT(. <= 0x80700000, "kernel image too large for -m 8M")
}
