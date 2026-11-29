/* Publish the staged ranges from the cache-off cold EL2h primary. */
    .text
    .global _start
_start:
    mrs     x7, sctlr_el2
    tbnz    x7, #0, .Lstop         /* M */
    tbnz    x7, #2, .Lstop         /* C */
    tbnz    x7, #12, .Lstop        /* I */

    /* OpenOCD's CPU stores completed with caches off. Order them, then
       clean to PoC by VA using the minimum D-cache line size from CTR. */
    dsb     sy
    mrs     x7, ctr_el0
    ubfx    x7, x7, #16, #4
    mov     x8, #4
    lsl     x8, x8, x7
    mov     x9, x1
    mov     x10, x1
    mov     x11, x2
    bl      .Lclean
    mov     x10, x0
    mov     x11, x3
    bl      .Lclean
    mov     x10, x4
    mov     x11, x5
    bl      .Lclean
    dsb     sy
    ic      iallu
    dsb     sy
    isb

    mov     x1, xzr
    mov     x2, xzr
    mov     x3, xzr
    br      x9

.Lclean:
    dc      cvac, x10
    add     x10, x10, x8
    cmp     x10, x11
    b.lo    .Lclean
    ret

.Lstop:
    wfe
    b       .Lstop
