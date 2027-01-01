/* The two TLB instructions mm/table.tkb takes (GitHub issue #2803). No logic:
 * no primitive is added for them (DECISIONS.md, the .S helper rule). */
    .text

/* amd64_invlpg(address): drop the translations of the page of `address`, and
 * the cached upper entries of the current tables. */
    .globl amd64_invlpg
    .type amd64_invlpg, @function
amd64_invlpg:
    invlpg (%rdi)
    retq
    .size amd64_invlpg, . - amd64_invlpg

/* amd64_tlb_flush_local(): drop every translation of this CPU that is not
 * global. */
    .globl amd64_tlb_flush_local
    .type amd64_tlb_flush_local, @function
amd64_tlb_flush_local:
    movq %cr3, %rax
    movq %rax, %cr3
    retq
    .size amd64_tlb_flush_local, . - amd64_tlb_flush_local

    .section .note.GNU-stack,"",@progbits
