/* The AMD64 kernel image (GitHub issue #2671), linked in the top 2 GiB as
   the kernel code model asks. The first page is the place of the headers
   that scripts/build_amd64_boot_image.py writes. Every section starts on a
   page and the next follows it, as PE asks, and each is one of text,
   read-only data and data. */
ENTRY(amd64_efi_entry)

PHDRS
{
    text PT_LOAD FLAGS(5);
    rodata PT_LOAD FLAGS(4);
    data PT_LOAD FLAGS(6);
}

SECTIONS
{
    . = 0xFFFFFFFF80000000;
    amd64_image_base = .;
    . += 0x1000;
    .text : {
        amd64_text_start = .;
        *(.text.boot) *(.text .text.*)
        . = ALIGN(4096);
        amd64_text_end = .;
    } :text
    .rodata : ALIGN(4096) {
        amd64_rodata_start = .;
        *(.rodata .rodata.*)
        . = ALIGN(4096);
        amd64_rodata_end = .;
    } :rodata
    /* The stacks come first in the writable segment, so that below the boot
       stack's guard is read-only data: a fault with the stack pointer at the
       guard's bottom cannot then push its frame into writable memory, and
       becomes a double fault. In the same output section as .data, they are
       zeros in the file. */
    .data : ALIGN(4096) {
        amd64_data_start = .;
        *(.bss.stacks)
        *(.data .data.*)
        . = ALIGN(4096);
    } :data
    .bss : {
        *(.bss .bss.*) *(COMMON)
        . = ALIGN(4096);
        amd64_image_end = .;
    } :data
    /DISCARD/ : { *(.note.*) *(.eh_frame) *(.comment) }
}

/* The first mapping's 32 tables of leaves (efi_entry.S). */
ASSERT(amd64_boot_stack_guard == amd64_data_start,
       "something writable is below the boot stack's guard")
ASSERT(amd64_image_end - amd64_image_base <= 32 * 0x200000,
       "the image is larger than the first mapping")

/* Stub n of exception_entry is at this address plus 16 * n. */
amd64_trap_stubs = amd64_trap_entry;
