/* TEMPORARY (GitHub issue #1671, D58): layout of the QEMU-only stand-in
 * ROM, qemu_virt_rom.S. QEMU virt loads the -bios image at 0x80000000;
 * the kernel starts at 0x80200000, so the ROM must stay below that. */
ENTRY(_start)
SECTIONS {
    . = 0x80000000;
    .text : { KEEP(*(.text.boot)) *(.text .text.*) }
    ASSERT(. <= 0x80200000, "stand-in ROM overlaps the kernel")
}
