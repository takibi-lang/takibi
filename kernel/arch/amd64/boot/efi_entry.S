// The entry of the AMD64 boot image (GitHub issue #2671): the PE entry
// point, the first mapping of the kernel half, one thunk per UEFI call, and
// the few instructions that the Takibi side cannot write. Run only under
// QEMU and OVMF (make amd64-boot-qemu), which does not reach `refuse`.
//
// Written from the UEFI Specification (the x64 calling convention, the
// system table and the boot services table) and the Intel SDM, volume 3A.
//
// Firmware enters amd64_efi_entry with RCX the image handle and RDX the
// system table, at the address where it loaded the image, with its own
// identity mapping. Everything before the jump to amd64_high is relative to
// RIP, since the image has no relocations. The jump goes to the address the
// image was linked at, in the top 2 GiB, through a top table that keeps the
// lower half of the firmware's: firmware addresses stay valid and boot
// services keep working. That first mapping is read, write and execute; the
// tables that main.tkb builds after ExitBootServices are not.
//
// The UEFI Specification promises the firmware an identity mapping, so a
// thunk gives it the stack and every pointer at the addresses of that
// mapping.

    .set PAGE, 4096
    // Tables of leaves of the first mapping: 2 MiB each. link.ld asserts
    // that the image is not larger.
    .set BOOT_LEAF_TABLES, 32

    // EFI_STATUS with the error bit.
    .set EFI_UNSUPPORTED, 0x8000000000000003
    // EFI_SYSTEM_TABLE.BootServices, and in EFI_BOOT_SERVICES the calls.
    .set SYSTEM_TABLE_BOOT_SERVICES, 0x60
    .set BOOT_GET_MEMORY_MAP, 0x38
    .set BOOT_HANDLE_PROTOCOL, 0x98
    .set BOOT_EXIT_BOOT_SERVICES, 0xE8
    // Amd64EfiHandover of firmware.tkb, which asserts these offsets: the
    // memory map at 0, then what GetMemoryMap answers about it.
    .set MEMORY_MAP_BYTES, 0x10000
    .set HANDOVER_MAP_SIZE, 0x10000
    .set HANDOVER_MAP_KEY, 0x10008
    .set HANDOVER_DESCRIPTOR_SIZE, 0x10010
    .set HANDOVER_DESCRIPTOR_VERSION, 0x10018

    .set KERNEL_CS, 0x08
    .set KERNEL_SS, 0x10

    .section .text.boot, "ax"
    .global amd64_efi_entry
amd64_efi_entry:
    cld
    // Five-level paging cannot be turned off here: give the image back to
    // the firmware, which reports the status. Nothing that the firmware
    // expects back (RBX, RBP, RDI, RSI, R12 to R15) is changed before this.
    movq %cr4, %rax
    testq $0x1000, %rax             // CR4.LA57
    jnz refuse

    movq %rcx, %r12                 // image handle
    movq %rdx, %r13                 // system table
    leaq amd64_image_base(%rip), %r14   // where the image was loaded
    // How far the link address is from where the image is.
    movabsq $amd64_image_base, %rax
    subq %r14, %rax
    movq %rax, efi_delta(%rip)

    // The loader zeroes the BSS; these tables do not depend on it.
    leaq boot_tables(%rip), %rdi
    xorl %eax, %eax
    movl $((3 + BOOT_LEAF_TABLES) * 512), %ecx
    rep stosq

    // The lower half of the firmware's top table.
    movq %cr3, %rsi
    andq $-PAGE, %rsi
    leaq boot_tables(%rip), %rdi
    movl $256, %ecx
    rep movsq

    // Entry 511 of the top table and 510 of the second name 0xFFFFFFFF80000000.
    leaq boot_tables(%rip), %rbx
    leaq PAGE + 3(%rbx), %rax           // present, writable
    movq %rax, 511 * 8(%rbx)
    leaq 2 * PAGE + 3(%rbx), %rax
    movq %rax, PAGE + 510 * 8(%rbx)
    leaq 3 * PAGE + 3(%rbx), %rax
    leaq 2 * PAGE(%rbx), %rdi
    movl $BOOT_LEAF_TABLES, %ecx
1:  movq %rax, (%rdi)
    addq $PAGE, %rax
    addq $8, %rdi
    decl %ecx
    jnz 1b
    // One leaf for each page of the image.
    leaq amd64_image_end(%rip), %rcx
    subq %r14, %rcx
    shrq $12, %rcx
    leaq 3(%r14), %rax
    leaq 3 * PAGE(%rbx), %rdi
2:  movq %rax, (%rdi)
    addq $PAGE, %rax
    addq $8, %rdi
    decq %rcx
    jnz 2b

    movq %rbx, %cr3
    movabsq $amd64_high, %rax
    jmp *%rax

amd64_high:
    leaq amd64_boot_stack_top(%rip), %rsp
    xorl %ebp, %ebp
    movq %r12, %rdi
    movq %r13, %rsi
    movq %r14, %rdx
    call amd64_boot_main
3:  cli
    hlt
    jmp 3b

refuse:
    movabsq $EFI_UNSUPPORTED, %rax
    ret

    .text
// usize amd64_efi_get_memory_map(system_table, handover)
// GetMemoryMap(&size, map, &key, &descriptor_size, &descriptor_version). A
// Microsoft x64 call: four registers, 32 bytes of shadow space, the fifth
// argument after it, and RSP a multiple of 16.
    .global amd64_efi_get_memory_map
amd64_efi_get_memory_map:
    movq efi_delta(%rip), %r11
    subq %r11, %rsp                 // the same stack, identity mapped
    subq $40, %rsp
    movq SYSTEM_TABLE_BOOT_SERVICES(%rdi), %rax
    subq %r11, %rsi                 // the handover, identity mapped
    movq $MEMORY_MAP_BYTES, HANDOVER_MAP_SIZE(%rsi)
    leaq HANDOVER_MAP_SIZE(%rsi), %rcx
    movq %rsi, %rdx
    leaq HANDOVER_MAP_KEY(%rsi), %r8
    leaq HANDOVER_DESCRIPTOR_SIZE(%rsi), %r9
    leaq HANDOVER_DESCRIPTOR_VERSION(%rsi), %r10
    movq %r10, 32(%rsp)
    call *BOOT_GET_MEMORY_MAP(%rax)
    addq $40, %rsp
    addq efi_delta(%rip), %rsp
    ret

// usize amd64_efi_loaded_image(system_table, image_handle, &interface)
// HandleProtocol(image_handle, &EFI_LOADED_IMAGE_PROTOCOL, &interface).
    .global amd64_efi_loaded_image
amd64_efi_loaded_image:
    movq efi_delta(%rip), %r11
    subq %r11, %rsp
    subq $40, %rsp
    movq SYSTEM_TABLE_BOOT_SERVICES(%rdi), %rax
    movq %rsi, %rcx
    movq %rdx, %r8
    subq %r11, %r8
    leaq efi_loaded_image_guid(%rip), %rdx
    subq %r11, %rdx
    call *BOOT_HANDLE_PROTOCOL(%rax)
    addq $40, %rsp
    addq efi_delta(%rip), %rsp
    ret

// usize amd64_efi_exit_boot_services(system_table, image_handle, map_key)
    .global amd64_efi_exit_boot_services
amd64_efi_exit_boot_services:
    subq efi_delta(%rip), %rsp
    subq $40, %rsp
    movq SYSTEM_TABLE_BOOT_SERVICES(%rdi), %rax
    movq %rsi, %rcx
    call *BOOT_EXIT_BOOT_SERVICES(%rax)     // the key is in RDX
    addq $40, %rsp
    addq efi_delta(%rip), %rsp
    ret

// void amd64_load_segments(): take CS and the data selectors from the GDT
// that lgdt loaded.
    .global amd64_load_segments
amd64_load_segments:
    pushq $KERNEL_CS
    leaq 4f(%rip), %rax
    pushq %rax
    lretq
4:  movw $KERNEL_SS, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    xorl %eax, %eax
    movw %ax, %fs
    movw %ax, %gs
    ret

    .section .rodata
    .balign 8
// EFI_LOADED_IMAGE_PROTOCOL_GUID, 5b1b31a1-9562-11d2-8e3f-00a0c969723b.
efi_loaded_image_guid:
    .long 0x5B1B31A1
    .word 0x9562, 0x11D2
    .byte 0x8E, 0x3F, 0x00, 0xA0, 0xC9, 0x69, 0x72, 0x3B

    .section .bss
    .balign PAGE
// The top table, the second and third, and the tables of leaves.
boot_tables:
    .skip (3 + BOOT_LEAF_TABLES) * PAGE
efi_delta:
    .skip 8

// The stacks, each above a page that the kernel's tables leave unmapped.
// link.ld puts this section first in the writable segment, and main.tkb maps
// around the guards in this order. The boot services ask for 128 KiB of stack.
    .section .bss.stacks, "aw", @nobits
    .balign PAGE
    .global amd64_boot_stack_guard
amd64_boot_stack_guard:
    .skip PAGE
    .skip 0x20000
    .global amd64_boot_stack_top
amd64_boot_stack_top:
    .global amd64_nmi_stack_guard
amd64_nmi_stack_guard:
    .skip PAGE
    .skip 0x4000
    .global amd64_nmi_stack_top
amd64_nmi_stack_top:
    .global amd64_double_fault_stack_guard
amd64_double_fault_stack_guard:
    .skip PAGE
    .skip 0x4000
    .global amd64_double_fault_stack_top
amd64_double_fault_stack_top:

    .section .note.GNU-stack,"",@progbits
