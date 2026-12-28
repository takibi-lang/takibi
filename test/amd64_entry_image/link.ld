/* GitHub issue #2698: the freestanding entry image, linked and loaded at
   1 MiB, mapped one to one. */
ENTRY(pvh_start)

SECTIONS
{
    . = 0x100000;
    .note.PVH : { KEEP(*(.note.PVH)) }
    .text : { *(.text.boot) *(.text .text.*) }
    .rodata : { *(.rodata .rodata.*) }
    .data : { *(.data .data.*) }
    .bss : { *(.bss .bss.*) *(COMMON) }
}

/* The generated system call entry (GitHub issue #2710), for IA32_LSTAR. */
syscall_entry_address = syscall_entry;
/* Stub n of the trap entry is here plus 16 * n. */
trap_entry_address = trap_entry;
