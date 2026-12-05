// A fresh static EL0 process for the opt-in QEMU mmap rollback test.
// Reserve an untouched private range first, then demand the same address
// on the shared retry. The first shared attempt is refused by the runner.
.text
.globl _start
_start:
    mov x0, #0
    mov x1, #0x3d
    lsl x1, x1, #12
    mov x3, #0x22
    bl map
    cmn x0, #4095
    b.hs failed
    mov x19, x0
    bl unmap
    cbnz x0, failed

    mov x0, x19
    mov x1, #0x3d
    lsl x1, x1, #12
    mov x3, #0x21
    bl map
    cmn x0, #12
    b.ne failed

    mov x0, x19
    mov x1, #0x3d
    lsl x1, x1, #12
    mov x3, #0x21
    bl map
    cmp x0, x19
    b.ne failed
    ldrb w9, [x19]
    cbnz w9, failed
    add x10, x19, #0x3d, lsl #12
    ldurb w9, [x10, #-1]
    cbnz w9, failed
    bl unmap
    cbnz x0, failed
    mov x0, #0
    b finish

failed:
    mov x0, #1
finish:
    mov x8, #93
    svc #0
    b .

map:
    mov x2, #3
    mov x4, #-1
    mov x5, #0
    mov x8, #222
    svc #0
    ret

unmap:
    mov x0, x19
    mov x1, #0x3d
    lsl x1, x1, #12
    mov x8, #215
    svc #0
    ret
.section .note.GNU-stack,"",%progbits
