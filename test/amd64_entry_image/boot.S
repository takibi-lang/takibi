# GitHub issue #2698: what a freestanding AMD64 image needs around the
# generated exception entry. QEMU's -kernel starts it by the PVH note, in
# 32-bit protected mode without paging. This file enters long mode, maps the
# first gigabyte and the local APIC one to one, loads a GDT and a TSS, points
# the 256 IDT gates at the generated stubs, and calls kmain. It also holds the few instructions
# that the Takibi side cannot write, and the programs that run in ring 3.
#
# Test code: every page is open to ring 3 but through the direct map's entry,
# and there is one CPU.

    .set KERNEL_CS, 0x08
    .set KERNEL_DS, 0x10
    .set TSS_SELECTOR, 0x38

    .section .note.PVH, "a", @note
    .balign 4
    .long 4, 8, 18              # XEN_ELFNOTE_PHYS32_ENTRY
    .asciz "Xen"
    .quad pvh_start

    .section .text.boot, "ax"
    .code32
    .global pvh_start
pvh_start:
    cli
    cld
    movl $pdpt, %eax            # present, writable, user
    orl $7, %eax
    movl %eax, pml4
    movl %eax, pml4+256*8       # the same memory at 0xffff800000000000
    # And, for ring 0 alone, at the base of the kernel's direct map
    # (mm/phys_map.tkb, 0xffff888000000000), for kernel.tkb's user tables.
    movl $pdpt, %eax
    orl $3, %eax
    movl %eax, pml4+273*8
    movl $pd, %eax
    orl $7, %eax
    movl %eax, pdpt
    xorl %ecx, %ecx             # 512 pages of 2 MiB
1:  movl %ecx, %eax
    shll $21, %eax
    orl $0x87, %eax
    movl %eax, pd(,%ecx,8)
    incl %ecx
    cmpl $512, %ecx
    jne 1b
    movl $pd_apic, %eax         # the local APIC at 0xfee00000, 2 MiB, uncached
    orl $3, %eax
    movl %eax, pdpt+3*8
    movl $0xfee0009b, pd_apic+503*8
    movl %cr4, %eax
    orl $0x20, %eax             # PAE
    movl %eax, %cr4
    movl $pml4, %eax
    movl %eax, %cr3
    movl $0xc0000080, %ecx      # EFER
    rdmsr
    orl $0x100, %eax            # long mode
    wrmsr
    movl %cr0, %eax
    orl $0x80010000, %eax       # paging, write protect
    movl %eax, %cr0
    lgdtl gdt_pointer
    ljmpl $KERNEL_CS, $long_start

    .code64
long_start:
    movw $KERNEL_DS, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    xorl %eax, %eax
    movw %ax, %fs
    movw %ax, %gs
    movabsq $boot_stack_top, %rsp

    # The TSS descriptor holds the address in four pieces.
    leaq tss(%rip), %rax
    leaq gdt+TSS_SELECTOR(%rip), %rdi
    movw $103, (%rdi)
    movw %ax, 2(%rdi)
    shrq $16, %rax
    movb %al, 4(%rdi)
    movb $0x89, 5(%rdi)
    movb $0, 6(%rdi)
    movb %ah, 7(%rdi)
    shrq $16, %rax
    movl %eax, 8(%rdi)
    movl $0, 12(%rdi)
    leaq trap_stack_top(%rip), %rax
    movq %rax, tss+4(%rip)      # RSP0: the stack of a trap from ring 3
    movw $104, tss+102(%rip)    # no I/O permission map
    leaq nmi_stack_top(%rip), %rax
    movq %rax, tss+36(%rip)     # IST1
    leaq double_fault_stack_top(%rip), %rax
    movq %rax, tss+44(%rip)     # IST2
    leaq debug_stack_top(%rip), %rax
    movq %rax, tss+52(%rip)     # IST3
    leaq machine_check_stack_top(%rip), %rax
    movq %rax, tss+60(%rip)     # IST4
    movw $TSS_SELECTOR, %ax
    ltr %ax

    # Gate n is an interrupt gate at the entry's stub n, 16 bytes each.
    xorl %ecx, %ecx
2:  movq %rcx, %rax
    shlq $4, %rax               # a gate is 16 bytes too
    leaq idt(%rip), %rdi
    addq %rax, %rdi
    leaq trap_entry(%rip), %rdx
    addq %rax, %rdx
    movw %dx, (%rdi)
    movw $KERNEL_CS, 2(%rdi)
    movb $0, 4(%rdi)
    movb $0x8e, 5(%rdi)
    shrq $16, %rdx
    movw %dx, 6(%rdi)
    shrq $16, %rdx
    movl %edx, 8(%rdi)
    movl $0, 12(%rdi)
    incl %ecx
    cmpl $256, %ecx
    jne 2b
    movb $0xee, idt+128*16+5(%rip)  # ring 3 may use int $0x80
    # NMI, double fault, debug and machine check on stacks of their own: they
    # can arrive while rsp is the program's.
    movb $3, idt+1*16+4(%rip)
    movb $1, idt+2*16+4(%rip)
    movb $2, idt+8*16+4(%rip)
    movb $4, idt+18*16+4(%rip)
    lidt idt_pointer(%rip)

    movb $0xff, %al             # both 8259s masked
    outb %al, $0x21
    outb %al, $0xa1

    call kmain
    movl $0x11, %edi

# void exit_qemu(code: usize): isa-debug-exit, or a halt without it.
    .global exit_qemu
exit_qemu:
    movl %edi, %eax
    outl %eax, $0xf4
1:  hlt
    jmp 1b

# A trap from ring 0 without an error code.
    .global trap_breakpoint
trap_breakpoint:
    int3
    ret

# A trap from ring 0 with an error code: #GP(0x100), a selector past the GDT.
# The faulting instruction is 2 bytes long.
    .global trap_bad_selector
trap_bad_selector:
    movw $0x100, %ax
    movw %ax, %fs
    ret

    .global user_code_address
user_code_address:
    leaq user_program(%rip), %rax
    ret
    .global user_stack_address
user_stack_address:
    leaq user_stack_top(%rip), %rax
    ret
    .global kernel_done_address
kernel_done_address:
    leaq kernel_done(%rip), %rax
    ret
    .global syscall_done_address
syscall_done_address:
    leaq syscall_done(%rip), %rax
    ret
# The stack that kernel_done and syscall_done start on, as after a call.
    .global kernel_done_stack_address
kernel_done_stack_address:
    leaq boot_stack_top-8(%rip), %rax
    ret
# A frame that exception_restore resumes, with room below it.
    .global first_frame_address
first_frame_address:
    leaq frame_stack_top-192(%rip), %rax
    ret

# GitHub issue #2819: an NMI from this CPU to itself, by the local APIC's
# interrupt command register: destination APIC ID 0, delivery mode NMI.
    .global send_self_nmi
send_self_nmi:
    movl $0xfee00300, %eax      # zero-extended into rax
    movl $0, 0x10(%rax)
    movl $0x4400, (%rax)
    ret
# A trap on the machine check vector, by int: the gate and its IST stack are
# those of a machine check.
    .global raise_vector_18
raise_vector_18:
    int $18
    ret
# The four IST stacks as they were at the start, after a handler on one of
# them was left for good. Not to be called on one of them.
    .global reset_ist_stacks
reset_ist_stacks:
    leaq user_stack_top(%rip), %rdi
    xorl %eax, %eax
    movl $4*8192/8, %ecx
    rep stosq
    ret

# GitHub issue #2761: an instruction breakpoint in DR0 raises #DB before the
# instruction runs, so a trap can be put between swapgs and its neighbours.
    .global set_breakpoint
set_breakpoint:
    movq %rdi, %dr0
    movl $0x401, %eax           # DR0, on execution
    movq %rax, %dr7
    ret
    .global clear_breakpoint
clear_breakpoint:
    movl $0x400, %eax
    movq %rax, %dr7
    ret
# The first `swapgs; iretq` (0f 01 f8 48 cf) from an address: the address of
# that iretq, in a restore to ring 3.
    .global find_iretq
find_iretq:
    leaq 3(%rdi), %rax
1:  cmpw $0xcf48, (%rax)
    jne 2f
    cmpw $0x010f, -3(%rax)
    jne 2f
    cmpb $0xf8, -1(%rax)
    je 3f
2:  incq %rax
    jmp 1b
3:  ret
# GitHub issue #2830: the iretq by which the NMI's handler returns. It is the
# first one from the body that stub 2 names -- two pushes of 2 bytes, then
# jmp rel32 -- which follows the four zero bytes of `movq $0` to the mark.
    .global nmi_return_iretq
nmi_return_iretq:
    leaq trap_entry+2*16+4(%rip), %rax
    movslq 1(%rax), %rcx
    leaq 5(%rax,%rcx), %rax
1:  cmpw $0xcf48, (%rax)
    jne 2f
    cmpl $0, -4(%rax)
    je 3f
2:  incq %rax
    jmp 1b
3:  ret
# A kernel function to stop at, outside every window.
    .global breakpoint_target
breakpoint_target:
    ret
    .global breakpoint_target_address
breakpoint_target_address:
    leaq breakpoint_target(%rip), %rax
    ret

# Ring 3. rbx and rax pass values to the kernel, and the kernel's answer
# comes back in rax. hlt is privileged, so the last trap is a #GP.
user_program:
    movq $0x1111, %rbx
    int $0x80
    movq %rax, %rcx
    int $0x80
    hlt
    jmp user_program

# The second program of ring 3 (GitHub issue #2710): no Takibi function can
# name a register, so the marks are made here. It sets AC and DF, then has no
# stack at all, and marks every register that `syscall` keeps.
    .global syscall_program
syscall_program:
    pushq $0x40602              # AC, DF, IF and the fixed bit 1
    popfq
    movabsq $0x80000000, %rsp   # no page is mapped there
    movq $0x5301, %rbx
    movq $0x5303, %rdx
    movq $0x5304, %rsi
    movq $0x5305, %rdi
    movq $0x5306, %rbp
    movq $0x5307, %r8
    movq $0x5308, %r9
    movq $0x5309, %r10
    movq $0x530b, %r12
    movq $0x530c, %r13
    movq $0x530d, %r14
    movq $0x530e, %r15
    movq $123, %rax
    syscall
    .global syscall_return_1
syscall_return_1:
    syscall                     # rax is the answer of the first
    .global syscall_return_2
syscall_return_2:
    movq $158, %rax             # arch_prctl(ARCH_SET_FS, &user_tls)
    movq $0x1002, %rdi
    leaq user_tls(%rip), %rsi
    syscall
    movq %rax, %rsi
    movq %fs:0, %rdi
    movq $1000, %rax
    syscall
    movq $158, %rax             # a base in the kernel half is refused
    movq $0x1002, %rdi
    movabsq $0xffffffff80000000, %rsi
    syscall
    movq %rax, %rdi
    movq $1001, %rax
    syscall
    ud2

# The program of a process's user window (GitHub issue #2803). kernel.tkb
# copies these bytes to a page there, so it names no address of its own but by
# rip and rsp: it uses its stack page, traps, writes its own text and reads the
# kernel's image, which the kernel expects to be refused.
    .global user_window_program
user_window_program:
    pushq $0x5e7
    popq %rbx
    int $0x80
    movb $0, user_window_program(%rip)
    movq 0x100000, %rax
    ud2
    .global user_window_program_end
user_window_program_end:

    .section .data
    .balign 8
    .global user_tls
user_tls:
    .quad 0x7175f5
gdt:
    .quad 0
    .quad 0x00af9a000000ffff    # 0x08 ring 0 code
    .quad 0x00cf92000000ffff    # 0x10 ring 0 data
    .quad 0, 0                  # 0x18, 0x20: empty, as in the kernel's GDT
    .quad 0x00cff2000000ffff    # 0x28 ring 3 data
    .quad 0x00affa000000ffff    # 0x30 ring 3 code
    .quad 0, 0                  # 0x38 TSS
gdt_end:
gdt_pointer:
    .word gdt_end - gdt - 1
    .quad gdt
idt_pointer:
    .word 256 * 16 - 1
    .quad idt

    .section .bss
    .balign 4096
    .global pml4
pml4:
    .skip 4096
pdpt:
    .skip 4096
pd:
    .skip 4096
pd_apic:
    .skip 4096
idt:
    .skip 256 * 16
tss:
    .skip 104
    # The boot stack fills a 32 KiB aligned run but for its last 16 bytes,
    # where the preempt word of a kernel stack is (kernel.tkb).
    .balign 32768
    .skip 32768 - 16
boot_stack_top:
    .global boot_preempt_word
boot_preempt_word:
    .skip 16
    .skip 16384
    .global trap_stack_top
trap_stack_top:
    .skip 16384
frame_stack_top:
    .skip 16384
user_stack_top:
    .skip 8192
nmi_stack_top:
    .skip 8192
double_fault_stack_top:
    .skip 8192
debug_stack_top:
    .skip 8192
machine_check_stack_top:

    .section .note.GNU-stack,"",@progbits
