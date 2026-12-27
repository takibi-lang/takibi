/* A static EL0 program linked at a fixed address (ET_EXEC, GitHub issue
 * #2495). It checks what execve gave it against the addresses that the linker
 * wrote into it, prints one line and exits 0; otherwise it exits with the
 * number of the check that failed. Nothing relocates it, so a kernel that maps
 * it elsewhere fails in the first check.
 */
.equ AT_PHDR, 3
.equ AT_ENTRY, 9
.equ ELF64_HEADER_BYTES, 64

.section .text, "ax"
.global _start
.type _start, %function
_start:
    mov x19, sp
    // 1: the code runs where the linker put it.
    mov w20, #1
    adr x0, _start
    ldr x1, =_start
    cmp x0, x1
    b.ne .Lfailed
    // The auxiliary vector follows argc, argv, its 0, envp and its 0.
    ldr x0, [x19]
    add x1, x19, x0, lsl #3
    add x1, x1, #16
.Lenvironment:
    ldr x0, [x1], #8
    cbnz x0, .Lenvironment
    mov x21, #0
    mov x22, #0
.Lauxiliary:
    ldp x2, x3, [x1], #16
    cmp x2, #AT_PHDR
    csel x21, x3, x21, eq
    cmp x2, #AT_ENTRY
    csel x22, x3, x22, eq
    cbnz x2, .Lauxiliary
    // 2: AT_PHDR is the table behind the ELF header, and its first entry reads.
    mov w20, #2
    ldr x0, =__ehdr_start + ELF64_HEADER_BYTES
    cmp x21, x0
    b.ne .Lfailed
    ldr w0, [x21]
    cbz w0, .Lfailed
    // 3: AT_ENTRY.
    mov w20, #3
    ldr x0, =_start
    cmp x22, x0
    b.ne .Lfailed
    // 4: an address stored in the file.
    mov w20, #4
    ldr x0, =stored_address
    ldr x1, [x0]
    cmp x0, x1
    b.ne .Lfailed
    // 5: the memory past the file's bytes is 0 and takes a store.
    mov w20, #5
    ldr x0, =zeroed
    ldr x1, [x0]
    cbnz x1, .Lfailed
    str x0, [x0]
    ldr x1, [x0]
    cmp x0, x1
    b.ne .Lfailed
    // 6: the heap starts at the first page after the image.
    mov w20, #6
    mov x0, #0
    mov x8, #214
    svc #0
    ldr x1, =_end + 4095
    and x1, x1, #~4095
    cmp x0, x1
    b.ne .Lfailed
    mov x0, #1
    ldr x1, =line
    mov x2, #line_end - line
    mov x8, #64
    svc #0
    mov w20, #0
.Lfailed:
    mov w0, w20
    mov x8, #93
    svc #0
    b .Lfailed
.size _start, .-_start
.ltorg

.section .rodata, "a"
line:
    .ascii "nested: a program at a fixed address ran\n"
line_end:

.section .data, "aw"
.balign 8
stored_address:
    .quad stored_address

.section .bss, "aw", %nobits
.balign 8
zeroed:
    .skip 8192
