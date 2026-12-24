#!/usr/bin/env python3
"""Offline controls for kernel linked-assembly invariant checks."""

import buildcheck_kernel_asm_invariants as checker

from pass_line import CaseCount, report_pass


def body(producer, spill=False):
    insns = [
        (0x1000, "mrs x8, SCTLR_EL1", "kernel_mmu_activate"),
        (0x1004, "orr w8, w8, w9", "kernel_mmu_activate"),
        (0x1008, producer, "kernel_mmu_activate"),
    ]
    if spill:
        insns.append((0x100C, "str x8, [sp, #0x8]", "kernel_mmu_activate"))
    insns.append((0x1010, "msr SCTLR_EL1, x8", "kernel_mmu_activate"))
    return insns


# GitHub issue #526: a control asserts the number of scenarios it ran.
CASES = CaseCount()


def verdict(insns):
    """One scenario: hand the checker a body and take its findings."""
    CASES.note()
    return checker.check_sctlr_allows_normal_memory_unaligned_access(insns)


def virtqueue_order_controls():
    """GitHub issues #2047 and #2484: each planted order must be refused."""
    index, entries, peek = checker.USED_INDEX, checker.USED_ENTRIES, checker.USED_PEEK
    good = {
        "memory_barrier_full": ["dsb ish", "ret"],
        checker.AVAIL_INDEX: ["mov x29, sp", "dsb ish", "ret"],
        "avail_publish": ["add x19, x8, x1, lsl #8", f"bl 0x1 <{checker.AVAIL_INDEX}>",
                          "str x0, [sp, #0x18]", "strh w0, [x19, #0x82]", "dsb sy", "ret"],
        checker.USED_SNAPSHOT: [f"bl 0x1 <{index}>", "mov w3, w1", f"bl 0x1 <{entries}>", "ret"],
        index: [f"bl 0x1 <{peek}>", "ret"],
        entries: ["mov w20, w3", f"bl 0x1 <{peek}>", "strh w25, [x19, #0x4]",
                  "strh w20, [x19, #0x6]", "ret"],
        peek: ["ldp x0, x1, [x29, #-0xa0]", "dsb sy", "ldp q6, q7, [x0, #0x20]", "ret"],
    }

    def problems(changes):
        CASES.note()
        insns, pc = [], 0x1000
        for name, texts in dict(good, **changes).items():
            for text in texts:
                insns.append((pc, text, name))
                pc += 4
        return (checker.check_virtio_avail_order(insns), checker.check_virtio_used_order(insns))

    assert problems({}) == ([], []), problems({})
    # A debug kernel calls the barrier instead of inlining it.
    called = {checker.AVAIL_INDEX: ["bl 0x1 <memory_barrier_full>", "ret"]}
    assert problems(called) == ([], [])
    for changes, side, diagnostic in (
            ({checker.AVAIL_INDEX: ["mov x29, sp", "nop", "ret"]}, 0, "has no barrier"),
            ({checker.AVAIL_INDEX: ["dsb ishld", "ret"]}, 0, "has no barrier"),
            (dict(called, memory_barrier_full=["nop", "ret"]), 0, "has no barrier"),
            ({checker.AVAIL_INDEX: []}, 0, "is not in this image"),
            ({"avail_publish": ["strh w0, [x19, #0x82]", "ret"]}, 0, "nothing calls"),
            ({"avail_publish": [f"bl 0x1 <{checker.AVAIL_INDEX}>", "strh w3, [x8, #0x84]",
                                "strh w0, [x19, #0x82]", "ret"]}, 0, "must be avail.idx"),
            ({"avail_publish": [f"bl 0x1 <{checker.AVAIL_INDEX}>", "bl 0x1 <avail_ring_set>",
                                "strh w0, [x19, #0x82]", "ret"]}, 0, "must be avail.idx"),
            ({peek: ["nop", "ldp q6, q7, [x0, #0x20]", "dsb sy", "ret"]}, 1, "no barrier before it"),
            ({peek: ["dsb ishst", "ldp q6, q7, [x0, #0x20]", "ret"]}, 1, "no barrier before it"),
            ({checker.USED_SNAPSHOT: [f"bl 0x1 <{entries}>", f"bl 0x1 <{index}>", "ret"]},
             1, "the idx is read before"),
            ({checker.USED_SNAPSHOT: [f"bl 0x1 <{entries}>", "ret"]}, 1, "the idx is read before"),
            ({checker.USED_SNAPSHOT: []}, 1, "is not in this image"),
            ({"other_reader": [f"bl 0x1 <{peek}>", "ret"]}, 1, "must be called once"),
            ({entries: ["mov w20, w3", f"bl 0x1 <{peek}>", "ldrh w25, [sp, #0xa]",
                        "strh w25, [x19, #0x6]", "ret"]}, 1, "must return the idx it was given")):
        found = problems(changes)
        assert not found[1 - side], (changes, found)
        assert len(found[side]) == 1 and diagnostic in found[side][0], (changes, found)


def xhci_event_order_controls():
    """GitHub issue #2492: each planted order must be refused."""
    written, ready, poll = checker.EVENT_WRITTEN, checker.EVENT_READY, checker.EVENT_POLL
    good = {
        checker.EVENT_NEXT: [f"bl 0x1 <{written}>", "tbz w0, #0x0, 0x100c <xhci_event_next+0xc>",
                             f"bl 0x1 <{poll}>", "ret"],
        written: [f"bl 0x1 <{ready}>", "ret"],
        ready: ["ldr w8, [x0]", "ret"],
        poll: ["ldp x8, x9, [sp, #0x10]", "dsb sy", "ldp w23, w24, [x0]", "ret"],
    }

    def problems(changes):
        CASES.note()
        insns, pc = [], 0x1000
        for name, texts in dict(good, **changes).items():
            for text in texts:
                insns.append((pc, text, name))
                pc += 4
        return checker.check_xhci_event_order(insns)

    assert problems({}) == [], problems({})
    for changes, diagnostic in (
            ({poll: ["nop", "ldp w23, w24, [x0]", "dsb sy", "ret"]}, "no barrier before it"),
            ({poll: ["dsb ish", "ldp w23, w24, [x0]", "ret"]}, "no barrier before it"),
            ({poll: ["dsb st", "ldp w23, w24, [x0]", "ret"]}, "no barrier before it"),
            ({checker.EVENT_NEXT: [f"bl 0x1 <{poll}>", f"bl 0x1 <{written}>", "ret"]},
             "is read before the TRB"),
            ({checker.EVENT_NEXT: ["tbz w0, #0x0, 0x1008 <xhci_event_next+0x8>",
                                   f"bl 0x1 <{written}>", f"bl 0x1 <{poll}>", "ret"]},
             "is read before the TRB"),
            ({checker.EVENT_NEXT: [f"bl 0x1 <{poll}>", "ret"]}, "is read before the TRB"),
            ({checker.EVENT_NEXT: []}, "is not in this image"),
            ({"other_reader": [f"bl 0x1 <{poll}>", "ret"]}, "must be called once"),
            ({written: ["ret"]}, "must be called once")):
        found = problems(changes)
        assert any(diagnostic in problem for problem in found), (changes, found)


def check_ext2_reader_drop_controls():
    name = checker.READER_DROP
    prologue = ["adrp x8, 0x2000 <counter>", "nop", "nop"]
    exclusive = ["ldxr x9, [x8]", "sub x10, x9, #0x1",
                 "stxr w11, x10, [x8]", f"cbnz w11, 0x10c <{name}+0xc>"]
    lse = ["nop", "nop", "mov x10, #-0x1", "ldadd x10, x9, [x8]"]
    rest = ["cmp x9, #0x1", f"b.eq 0x128 <{name}+0x28>", "ret",
            "dsb ish", "bl 0x300 <ext2_mutation_in_flight>", "ret"]

    def instructions(decrement):
        code = [(0x100 + i * 4, text, name)
                for i, text in enumerate(prologue + decrement + rest)]
        return code + [(0x200, f"bl 0x100 <{name}>", "ext2_read_admit"),
                       (0x204, "dsb ish", "ext2_read_leave"),
                       (0x208, f"bl 0x100 <{name}>", "ext2_read_leave")]

    for decrement in (exclusive, lse):
        CASES.note()
        findings = checker.check_ext2_reader_drop(instructions(decrement))
        assert not findings, findings
    CASES.note()
    early_barrier = {0x104: "dsb ish", 0x128: "nop"}
    findings = checker.check_ext2_reader_drop([
        (pc, early_barrier.get(pc, text), fn) for pc, text, fn in instructions(exclusive)
    ])
    assert findings == ["ext2 last-reader wake: writer observation lacks DSB ISH after the committed decrement"]
    for site, replacement, diagnostic in (
            (0x128, "nop", "writer observation lacks DSB ISH"),
            (0x118, "dsb ish", "missing committed decrement"),
            (0x104, f"b 0x11c <{name}+0x1c>", "bypasses the start"),
            (0x120, f"b.eq 0x12c <{name}+0x2c>", "writer observation lacks DSB ISH"),
            (0x120, f"b.eq 0x130 <{name}+0x30>", "return bypasses decrement or last-reader"),
            (0x204, "nop", "admitted release lacks a straight-line barrier"),
            (0x200, f"b 0x100 <{name}>", "expected two direct helper calls")):
        CASES.note()
        code = [(pc, replacement if pc == site else text, fn)
                for pc, text, fn in instructions(exclusive)]
        findings = checker.check_ext2_reader_drop(code)
        assert len(findings) == 1 and diagnostic in findings[0], (replacement, findings)


def check_stack_cache_dispatch_controls():
    name = "scheduled_process_alloc_finish"
    code = [
        (0x100, "add x8, sp, #0x100", name),
        (0x104, "bl 0x200 <scheduled_process_take_spare_stack_run>", name),
        (0x108, "ldr w9, [sp, #0x100]", name),
        (0x10c, "cmp w9, #0x1", name),
        (0x110, "b.ne 0x11c <scheduled_process_alloc_finish+0x1c>", name),
        (0x114, "bl 0x300 <scheduled_process_adopt_stack_run>", name),
        (0x118, "b 0x128 <scheduled_process_alloc_finish+0x28>", name),
        (0x11c, "bl 0x400 <page_stack_backing_alloc>", name),
        (0x120, "bl 0x500 <mmu_process_stack_map>", name),
        (0x124, "b 0x114 <scheduled_process_alloc_finish+0x14>", name),
        (0x128, "bl 0x600 <address_space_ensure_root_owned>", name),
    ]
    CASES.note()
    assert not checker.check_process_stack_cache_dispatch(code)
    CASES.note()
    slot_only = code[:-1] + [(0x128, "bl 0x600 <address_space_ensure_root>", name)]
    assert checker.check_process_stack_cache_dispatch(slot_only) == [
        "process stack cache: unrecognized spare result dispatch"]
    CASES.note()
    code[6] = (0x118, "b 0x120 <scheduled_process_alloc_finish+0x20>", name)
    assert checker.check_process_stack_cache_dispatch(code) == [
        "process stack cache: Full reaches fresh stack mapper"]


def check_stack_retirement_controls():
    release = "mmu_process_stack_release"
    remove = "mmu_process_stack_remove"
    invalidate = "mmu_tlb_invalidate_all"
    code = [
        (0x100, "bl 0x400 <mmu_process_stack_va>", release),
        (0x104, "cbz x0, 0x11c <mmu_process_stack_release+0x1c>", release),
        (0x108, "bl 0x500 <mmu_process_stack_l3>", release),
        (0x10c, "cbz x0, 0x11c <mmu_process_stack_release+0x1c>", release),
        (0x110, "b 0x124 <mmu_process_stack_release+0x24>", release),
        (0x114, "tbz w0, #0, 0x11c <mmu_process_stack_release+0x1c>", release),
        (0x118, "bl 0x600 <page_transferred_release_physical>", release),
        (0x11c, "bl 0x700 <page_stack_backing_free>", release),
        (0x120, "ret", release),
        (0x124, "bl 0x200 <mmu_process_stack_remove>", release),
        (0x128, "b 0x114 <mmu_process_stack_release+0x14>", release),
        (0x200, "bl 0x800 <mmu_table_entry_write>", remove),
        (0x204, "cbnz x0, 0x20c <mmu_process_stack_remove+0xc>", remove),
        (0x208, "bl 0x800 <mmu_table_entry_write>", remove),
        (0x20c, "bl 0x300 <mmu_tlb_invalidate_all>", remove),
        (0x210, "ret", remove),
        (0x300, "dsb ishst", invalidate),
        (0x304, "tlbi vmalle1is", invalidate),
        (0x308, "dsb ish", invalidate),
        (0x30c, "isb", invalidate),
        (0x310, "ret", invalidate),
    ]
    code.extend((0x700 + page * 4, "bl 0x900 <page_free>", "page_stack_backing_free")
                for page in range(7))
    code.append((0x71c, "ret", "page_stack_backing_free"))
    CASES.note()
    assert not checker.check_process_stack_retirement(code)
    for site, change, reason in (
            (0x710, "nop", "expected seven straight-line"),
            (0x110, "bl 0x900 <page_free>", "bypasses bundle cleanup"),
            (0x104, "cbnz x0, 0x11c <release+0x1c>", "lacks its immediate zero test"),
            (0x110, "b 0x11c <release+0x1c>", "page_stack_backing_free before alias removal"),
            (0x110, "b 0x118 <release+0x18>", "page_transferred_release_physical before alias removal"),
            (0x204, "cbnz x0, 0x210 <remove+0x10>", "before mmu_tlb_invalidate_all"),
            (0x210, "bl 0x800 <mmu_table_entry_write>", "descriptor write after invalidation"),
            (0x304, "tlbi vmalle1", "expected straight-line broadcast"),
            (0x308, "dsb ishst", "expected straight-line broadcast"),
            (0x300, "b 0x310 <invalidate+0x10>", "expected straight-line broadcast")):
        CASES.note()
        mutated = [(pc, change if pc == site else text, name) for pc, text, name in code]
        findings = checker.check_process_stack_retirement(mutated)
        assert any(reason in finding for finding in findings), (change, findings)
    # The empty address slot's release, called where nothing is inlined
    # (#1841 slice 20): one leaf passes, one that calls on or a second call
    # does not.
    slot = [(0x6fc, "bl 0xa00 <stack_slot_free>", "page_stack_backing_free"),
            (0xa00, "nop", "stack_slot_free"), (0xa04, "ret", "stack_slot_free")]
    CASES.note()
    assert not checker.check_process_stack_retirement(slot[:1] + code + slot[1:])
    again = (0x6f8, "bl 0xa00 <stack_slot_free>", "page_stack_backing_free")
    calls = (0xa00, "bl 0x900 <page_free>", "stack_slot_free")
    for planted in ([again] + slot[:1] + code + slot[1:],
                    slot[:1] + code + [calls] + slot[2:],
                    slot[:1] + code):
        CASES.note()
        findings = checker.check_process_stack_retirement(planted)
        assert any("not one empty leaf" in f for f in findings), findings


def check_crash_snapshot_output_controls():
    name = "crash_snapshot_copy_saved_frame"
    body = [
        "ldr x2, [x0, #0xf8]", "str x2, [x1]",
        "ldr x2, [x0, #0x100]", "str x2, [x1, #0x8]",
        "ldr x2, [x0, #0x108]", "str x2, [x1, #0x10]",
        "ldr x2, [x0, #0x320]", "str x2, [x1, #0x18]",
        "ret",
    ]
    code = [(0x100 + index * 4, insn, name) for index, insn in enumerate(body)]
    CASES.note()
    assert not checker.check_crash_snapshot_output(code)
    CASES.note()
    assert checker.check_crash_snapshot_output([]) == [f"crash snapshot output: missing {name}"]
    for index, replacement, reason in (
            (3, "nop", "64-bit store at x1 + 8"),
            (3, "str w2, [x1, #0x8]", "64-bit store at x1 + 8"),
            (3, "str x2, [x3, #0x8]", "64-bit store at x1 + 8"),
            (7, "str x2, [x1, #0x20]", "64-bit store at x1 + 24"),
            (0, "str x2, [x0]", "64-bit store at x1 + 0"),
            (0, "mov x1, x0", "64-bit store at x1 + 0"),
            (0, "ret", "64-bit store at x1 + 0"),
            (0, "ldr x30, [x0, #0xf8]", "64-bit store at x1 + 0"),
            (8, "b 0x100 <crash_snapshot_copy_saved_frame>", "one return")):
        CASES.note()
        changed = [(pc, replacement if i == index else insn, fn)
                   for i, (pc, insn, fn) in enumerate(code)]
        findings = checker.check_crash_snapshot_output(changed)
        assert findings and reason in findings[0], (replacement, findings)


def check_identity_table_publication_controls():
    name = "mmu_init_kernel_identity_tables"
    code = [
        (0x100, "bl 0x200 <mmu_init_identity_l3>", name),
        (0x104, "bl 0x300 <mmu_table_entry_write>", name),
        (0x108, f"b.ne 0x100 <{name}>", name),
        (0x10c, "dsb ishst", name),
        (0x110, "ret", name),
    ]
    CASES.note()
    assert not checker.check_identity_table_publication(code)
    for changes in (
            {0x10c: "nop"},
            {0x108: f"b.ne 0x110 <{name}+0x10>"},
            {0x104: "dsb ishst", 0x10c: "bl 0x300 <mmu_table_entry_write>"}):
        CASES.note()
        changed = [(pc, changes.get(pc, text), fn) for pc, text, fn in code]
        findings = checker.check_identity_table_publication(changed)
        assert findings and "return before a post-write dsb ishst" in findings[0], findings


def check_user_l3_retirement_controls():
    release = "address_space_release_user_mappings"
    unlink = "mmu_user_leaf_remove"
    invalidate = "mmu_tlb_invalidate_asid"
    code = [
        (0x100, "bl 0x500 <mmu_user_leaf_physical>", release),
        (0x104, "nop", release),
        (0x108, "bl 0x200 <mmu_user_leaf_remove>", release),
        (0x10c, "bl 0x400 <address_space_backing_read>", release),
        (0x110, "str x3, [sp, #0x10]", release),
        (0x114, "cbz x3, 0x120 <release+0x20>", release),
        (0x118, "mov x0, x3", release),
        (0x11c, "bl 0x300 <mmu_tlb_invalidate_asid>", release),
        (0x120, "bl 0x600 <page_transferred_release_physical>", release),
        (0x124, "b.eq 0x120 <release+0x20>", release),
        (0x128, "b.ne 0x100 <release>", release),
        (0x12c, "ret", release),
        (0x200, "bl 0x700 <mmu_table_entry_write>", unlink),
        (0x204, "dsb ishst", unlink),
        (0x208, "ret", unlink),
        (0x300, "tlbi aside1is, x8", invalidate),
        (0x304, "dsb ish", invalidate),
        (0x308, "isb", invalidate),
        (0x30c, "ret", invalidate),
    ]
    normal = [(pc, "nop" if pc == 0x10c else
               "bl 0x400 <address_space_backing_read>" if pc == 0x110 else insn, fn)
              for pc, insn, fn in code]
    for positive in (normal, code):
        CASES.note()
        assert not checker.check_user_l3_retirement(positive)

    for site, change, reason in (
            (0x104, "b.eq 0x120 <release+0x20>", "table return bypasses"),
            (0x104, "bl 0x600 <page_transferred_release_physical>", "table return bypasses"),
            (0x108, "nop", "missing lookup, unlink"),
            (0x104, "b 0x10c <release+0xc>", "unreachable lookup, unlink"),
            (0x104, "b.eq 0x118 <release+0x18>", "branch enters"),
            (0x114, "cbz x3, 0x124 <release+0x24>", "unsupported ASID guard"),
            (0x118, "b 0x120 <release+0x20>", "unsupported ASID guard"),
            (0x204, "nop", "unexpected unlink emission"),
            (0x304, "nop", "unexpected invalidate emission")):
        CASES.note()
        mutated = [(pc, change if pc == site else text, fn) for pc, text, fn in code]
        findings = checker.check_user_l3_retirement(mutated)
        assert any(reason in finding for finding in findings), (change, findings)


def check_owned_user_l3_retirement_controls():
    release = "address_space_release_user_mappings"
    unlink = "mmu_user_leaf_remove"
    invalidate = "mmu_tlb_invalidate_asid"
    complete = "address_space_leaf_table_complete_batch"
    flush = "address_space_leaf_table_flush_batch"
    returned = "address_space_leaf_table_return_detached"
    code = [
        (0x100, "bl 0x500 <mmu_user_leaf_physical>", release),
        (0x104, f"bl 0x200 <{unlink}>", release),
        (0x108, "bl 0x900 <address_space_leaf_table_mark_detached>", release),
        (0x10c, "stp x0, x1, [x9, #0x18]", release),
        (0x110, f"bl 0x400 <{complete}>", release),
        (0x114, "ret", release),
        (0x200, "bl 0x700 <mmu_table_entry_write>", unlink),
        (0x204, "dsb ishst", unlink),
        (0x208, "ret", unlink),
        (0x300, "tlbi aside1is, x8", invalidate),
        (0x304, "dsb ish", invalidate),
        (0x308, "isb", invalidate),
        (0x30c, "ret", invalidate),
        (0x400, "mov x19, x0", complete),
        (0x404, f"bl 0x600 <{flush}>", complete),
        (0x408, "mov x0, x19", complete),
        (0x40c, f"bl 0x800 <{returned}>", complete),
        (0x410, "ret", complete),
        (0x600, "bl 0xa00 <address_space_asid>", flush),
        (0x604, f"cbz x0, 0x60c <{flush}+0xc>", flush),
        (0x608, f"bl 0x300 <{invalidate}>", flush),
        (0x60c, "ret", flush),
        (0x800, "bl 0xb00 <page_free>", returned),
        (0x804, "ret", returned),
    ]
    CASES.note()
    assert not checker.check_user_l3_retirement(code)
    debug = [(0x5fc, text, fn) if pc == 0x600 else (pc, text, fn)
             for pc, text, fn in code]
    debug.append((0x600, "str x0, [sp, #0x8]", flush))
    debug.sort()
    CASES.note()
    assert not checker.check_user_l3_retirement(debug)

    for site, change, reason in (
            (0x100, f"b.eq 0x108 <{release}+0x8>", "missing lookup"),
            (0x104, f"b.eq 0x108 <{release}+0x8>", "missing lookup, unlink"),
            (0x10c, "nop", "missing detached handle pair store"),
            (0x400, f"b.eq 0x408 <{complete}+0x8>", "table return bypasses the scoped flush"),
            (0x408, "mov x0, x20", "different batch storage"),
            (0x604, f"cbz x1, 0x60c <{flush}+0xc>", "unexpected scoped ASID zero guard"),
            (0x800, "bl 0xb00 <page_transferred_release_physical>", "must return its owner")):
        CASES.note()
        mutated = [(pc, change if pc == site else text, fn) for pc, text, fn in code]
        findings = checker.check_user_l3_retirement(mutated)
        assert any(reason in finding for finding in findings), (change, findings)


def close_slot_frame(shape):
    """A close caller's debug frame in one prologue shape (#1571)."""
    reserve = "bl 0x9000 <kernel_process_close_slot_reserve>"
    final = f"bl 0x8000 <{checker.CLOSE_SLOT_FINALIZER}>"
    if shape == "new":
        prologue = ["sub sp, sp, #0x1d0", "stp x29, x30, [sp, #0x190]"]
        epilogue = ["ldp x29, x30, [sp, #0x190]", "add sp, sp, #0x1d0", "ret"]
    else:
        prologue = ["stp x29, x30, [sp, #-0x60]!", "sub sp, sp, #0x190"]
        epilogue = ["add sp, sp, #0x190", "ldp x29, x30, [sp], #0x60", "ret"]
    return prologue + ["add x1, sp, #0xc0", reserve,
                       "add x2, sp, #0xc0", final] + epilogue


def close_slot_verdict(caller_lines):
    CASES.note()
    finalizer = ["mov x19, x2", "mov x0, x19",
                 "bl 0x9100 <trial_process_close_park_busy>", "mov x1, x19",
                 "bl 0x9200 <trial_process_close_park_readers>", "ret"]
    insns = [(0x8000 + i * 4, text, checker.CLOSE_SLOT_FINALIZER)
             for i, text in enumerate(finalizer)]
    caller = {0x7000 + i * 4: text for i, text in enumerate(caller_lines)}
    final_pc = next(pc for pc, text in caller.items()
                    if checker.CLOSE_SLOT_FINALIZER in text)
    return checker.check_close_slot_out_of_line(insns, caller, final_pc)


def check_close_slot_frame_controls():
    """Both prologue shapes accepted; each weakened new shape refused (#1571)."""
    verdicts = {}
    for name in ("old", "new"):
        found = close_slot_verdict(close_slot_frame(name))
        verdicts[name + " shape"] = found
        assert not found, (name, found)
    new = close_slot_frame("new")
    refused = {
        # The 192-byte slot at 0x100 runs into the saves at 0x190.
        "save area overlaps the slot": [
            line.replace("add x1, sp, #0xc0", "add x1, sp, #0x100")
                .replace("add x2, sp, #0xc0", "add x2, sp, #0x100")
            for line in new],
        "two allocations": new[:1] + ["sub sp, sp, #0x10"] + new[1:-2]
                           + ["add sp, sp, #0x10"] + new[-2:],
        "missing ldp": [line for line in new if not line.startswith("ldp")],
        "release by a different add": new[:-2] + ["add sp, sp, #0x1c0", "ret"],
    }
    for reason, lines in refused.items():
        found = close_slot_verdict(lines)
        verdicts[reason] = found
        assert found, reason
    return verdicts


def main():
    accepted = [
        "and x8, x8, #0xfffffffffffffffd",
        "bic x8, x8, #0x2",
    ]
    for producer in accepted:
        failures = verdict(body(producer))
        if failures:
            print("FAIL kernel-asm-alignment control: accepted form failed")
            return 1

    failures = verdict(body("and x8, x8, #0xfffffffffffffffd", spill=True))
    if failures:
        print("FAIL kernel-asm-alignment control: debug spill hid A-bit clear")
        return 1

    failures = verdict(body("orr x8, x8, #0x2"))
    if len(failures) != 1 or "SCTLR_EL1.A" not in failures[0]:
        print("FAIL kernel-asm-alignment control: A-bit set was not rejected")
        return 1

    failures = verdict([])
    if len(failures) != 1 or "unverified" not in failures[0]:
        print("FAIL kernel-asm-alignment control: missing function passed")
        return 1

    # GitHub issue #1032: SCTLR_EL1.WXN reconstructed through mov/movk.
    def wxn_body(movk):
        return [
            (0x5000, "mov w9, #0x1005             // =4101", "kernel_mmu_activate"),
            (0x5004, movk, "kernel_mmu_activate"),
            (0x5008, "mrs x8, SCTLR_EL1", "kernel_mmu_activate"),
            (0x500C, "orr x8, x8, x9", "kernel_mmu_activate"),
            (0x5010, "and x8, x8, #0xfffffffffffffffd", "kernel_mmu_activate"),
            (0x5014, "msr SCTLR_EL1, x8", "kernel_mmu_activate"),
        ]
    CASES.note()
    if checker.check_sctlr_sets_wxn(wxn_body("movk w9, #0x8, lsl #16")):
        print("FAIL kernel-asm-wxn control: a WXN-setting write was refused")
        return 1
    CASES.note()
    failures = checker.check_sctlr_sets_wxn(wxn_body("movk w9, #0x0, lsl #16"))
    if len(failures) != 1 or "WXN" not in failures[0]:
        print("FAIL kernel-asm-wxn control: a write without WXN passed")
        return 1
    CASES.note()
    failures = checker.check_sctlr_sets_wxn([])
    if len(failures) != 1 or "unverified" not in failures[0]:
        print("FAIL kernel-asm-wxn control: missing function passed")
        return 1

    # GitHub issue #1032: SPAN (bit 23) and A (bit 1) cleared through an AND
    # with a mov/movk-built register, since no logical immediate encodes both.
    def span_body(movk):
        return [
            (0x6000, "mrs x8, SCTLR_EL1", "kernel_mmu_activate"),
            (0x6004, "mov x9, #-0x3               // =-3", "kernel_mmu_activate"),
            (0x6008, movk, "kernel_mmu_activate"),
            (0x600C, "and x8, x8, x9", "kernel_mmu_activate"),
            (0x6010, "msr SCTLR_EL1, x8", "kernel_mmu_activate"),
        ]
    CASES.note()
    good = span_body("movk x9, #0xff7f, lsl #16")
    if (checker.check_sctlr_clears_span(good) or
            checker.check_sctlr_allows_normal_memory_unaligned_access(good)):
        print("FAIL kernel-asm-span control: a SPAN- and A-clearing write was refused")
        return 1
    CASES.note()
    failures = checker.check_sctlr_clears_span(span_body("movk x9, #0xffff, lsl #16"))
    if len(failures) != 1 or "SPAN" not in failures[0]:
        print("FAIL kernel-asm-span control: a write leaving SPAN set passed")
        return 1
    CASES.note()
    failures = checker.check_sctlr_clears_span([])
    if len(failures) != 1 or "unverified" not in failures[0]:
        print("FAIL kernel-asm-span control: missing function passed")
        return 1

    # GitHub issue #1032: PSTATE.PAN written only by the user-access leaves.
    leaves = [
        (0x7000, "msr PAN, #0x1", "user_access_pan_enable"),
        (0x7004, "msr PAN, #0x0", "user_access_open"),
        (0x7008, "msr PAN, #0x1", "user_access_close"),
    ]
    CASES.note()
    if checker.check_pan_writes(leaves):
        print("FAIL kernel-asm-pan control: the three leaves were refused")
        return 1
    CASES.note()
    failures = checker.check_pan_writes(
        leaves + [(0x700C, "msr PAN, #0x0", "copy_from_user")])
    if len(failures) != 1 or "outside the user-access leaves" not in failures[0]:
        print("FAIL kernel-asm-pan control: a PAN clear outside the window passed")
        return 1
    CASES.note()
    failures = checker.check_pan_writes(leaves[:1] + leaves[2:])
    if len(failures) != 1 or "user_access_open" not in failures[0]:
        print("FAIL kernel-asm-pan control: a missing window opener passed")
        return 1

    # A PAN leaf used as a memory frame must match its entire symbol.
    pan_symbols = {
        "user_access_open": [(0x6ffc, 12, "FUNC", "GLOBAL", "DEFAULT", "1")],
        "user_access_close": [(0x7008, 8, "FUNC", "GLOBAL", "DEFAULT", "1")],
    }
    pan_words = {
        "user_access_open": [(0x6ffc, 0xd5033fdf), (0x7000, 0xd500409f), (0x7004, 0xd65f03c0)],
        "user_access_close": [(0x7008, 0xd500419f), (0x700c, 0xd65f03c0)],
    }
    CASES.note()
    assert not checker.pan_leaf_frame_problems(pan_symbols, pan_words)
    for size, kind, binding in ((8, "FUNC", "GLOBAL"), (12, "NOTYPE", "GLOBAL"),
                                 (12, "FUNC", "WEAK")):
        mutated = dict(pan_symbols, user_access_open=[
            (0x6ffc, size, kind, binding, "DEFAULT", "1")])
        CASES.note()
        assert checker.pan_leaf_frame_problems(mutated, pan_words)
    for word in (0xf9000000, 0x94000000, 0xd500419f):
        mutated = dict(pan_words, user_access_open=[
            (0x6ffc, 0xd5033fdf), (0x7000, 0xd500409f), (0x7004, word)])
        CASES.note()
        assert checker.pan_leaf_frame_problems(pan_symbols, mutated)
    # GitHub issue #2106: the opener without its ISB, removed or replaced.
    CASES.note()
    assert checker.pan_leaf_frame_problems(
        dict(pan_symbols, user_access_open=[(0x7000, 8, "FUNC", "GLOBAL", "DEFAULT", "1")]),
        dict(pan_words, user_access_open=[(0x7000, 0xd500409f), (0x7004, 0xd65f03c0)]))
    CASES.note()
    failures = checker.pan_leaf_frame_problems(pan_symbols, dict(pan_words, user_access_open=[
        (0x6ffc, 0xd503201f), (0x7000, 0xd500409f), (0x7004, 0xd65f03c0)]))
    assert len(failures) == 1 and "ISB" in failures[0], failures
    CASES.note()
    assert checker.pan_leaf_frame_problems({"user_access_close": pan_symbols["user_access_close"]},
                                           pan_words)

    # GitHub issue #920: every EL0 eret resets the GIC priority mask.
    pmr_ok = [
        (0x3000, "bl 0x4000 <irq_mask_reset_el0>", "kernel_process_stack_switch_complete"),
        (0x3004, "ret", "kernel_process_stack_switch_complete"),
        (0x3400, "bl 0x3000 <kernel_process_stack_switch_complete>", "kernel_irq_return_complete"),
        (0x3404, "bl 0x3c00 <kernel_net_retransmit_pass>", "kernel_irq_return_complete"),
        (0x3408, "bl 0x4000 <irq_mask_reset_el0>", "kernel_irq_return_complete"),
        (0x2000, "bl 0x3400 <kernel_irq_return_complete>", "el0_irq_entry"),
        (0x2004, "eret", "el0_irq_entry"),
        (0x2100, "bl 0x4000 <irq_mask_reset_el0>", "el0_sync_body"),
        (0x2104, "eret", "el0_sync_body"),
        (0x2200, "eret", "el1_current_irq_entry"),
    ]
    CASES.note()
    if checker.check_el0_return_resets_pmr(pmr_ok):
        print("FAIL kernel-asm-pmr control: a correct EL0 return was refused")
        return 1
    CASES.note()
    missing = [i for i in pmr_ok if i[1] != "bl 0x4000 <irq_mask_reset_el0>" or i[2] != "el0_sync_body"]
    failures = checker.check_el0_return_resets_pmr(missing)
    if len(failures) != 1 or "el0_sync_body returns to EL0" not in failures[0]:
        print("FAIL kernel-asm-pmr control: an EL0 eret without the reset passed")
        return 1
    CASES.note()
    hook_without = [i for i in pmr_ok if i[2] != "kernel_process_stack_switch_complete" or i[1] == "ret"]
    failures = checker.check_el0_return_resets_pmr(hook_without)
    if len(failures) != 1 or "does not call irq_mask_reset_el0" not in failures[0]:
        print("FAIL kernel-asm-pmr control: a hook without the reset passed")
        return 1
    # GitHub issue #846: the wrapper resets the mask again after the pass.
    CASES.note()
    failures = checker.check_el0_return_resets_pmr(
        [i for i in pmr_ok if i[0] != 0x3408])
    if len(failures) != 1 or "kernel_irq_return_complete does not call" not in failures[0]:
        print("FAIL kernel-asm-pmr control: a retransmit wrapper without the "
              "reset after the pass passed")
        return 1
    CASES.note()
    failures = checker.check_el0_return_resets_pmr(pmr_ok + [(0x2300, "eret", "new_el0_return")])
    if len(failures) != 1 or "new_el0_return" not in failures[0]:
        print("FAIL kernel-asm-pmr control: an unlisted eret function passed")
        return 1

    # GitHub issue #1551: the debug image calls cpu.tkb's inline wrapper; the
    # call counts as its body, and a wrapper that lost the reset is refused.
    wrapper_body = [(0x5000, "stp x29, x30, [sp, #-0x10]!", "irq_mask_reset_user"),
                    (0x5004, "bl 0x4000 <irq_mask_reset_el0>", "irq_mask_reset_user"),
                    (0x5008, "ret", "irq_mask_reset_user")]
    via_wrapper = [(a, t.replace("0x4000 <irq_mask_reset_el0>", "0x5000 <irq_mask_reset_user>"), f)
                   for a, t, f in pmr_ok]
    CASES.note()
    if checker.check_el0_return_resets_pmr(checker.expand_arch_wrappers(via_wrapper + wrapper_body)):
        print("FAIL kernel-asm-pmr control: a reset through the arch wrapper was refused")
        return 1
    CASES.note()
    hollow = [i for i in wrapper_body if "irq_mask_reset_el0" not in i[1]]
    if not checker.check_el0_return_resets_pmr(checker.expand_arch_wrappers(via_wrapper + hollow)):
        print("FAIL kernel-asm-pmr control: an arch wrapper without the reset passed")
        return 1

    handoff_ok = [
        (0x2000, "mov sp, x0", "el0_irq_entry"),
        (0x2004, "msr DAIFSet, #0x2", "el0_irq_entry"),
        (0x2008, "mov x0, sp", "el0_irq_entry"),
        (0x200C, "bl 0x3400 <kernel_irq_return_complete>",
         "el0_irq_entry"),
        (0x2100, "mov sp, x0", "el0_context_resume"),
        (0x2104, "msr DAIFSet, #0x2", "el0_context_resume"),
        (0x2108, "mov x0, sp", "el0_context_resume"),
        (0x210C, "bl 0x3000 <kernel_process_stack_switch_complete>",
         "el0_context_resume"),
        (0x2200, "mov sp, x0", "el1_current_irq_entry"),
        (0x2204, "msr DAIFSet, #0x2", "el1_current_irq_entry"),
        (0x2208, "mov x0, sp", "el1_current_irq_entry"),
        (0x220C, "bl 0x3500 <kernel_irq_el1_return_complete>",
         "el1_current_irq_entry"),
        (0x3000, "bl 0x3800 <kernel_signal_return_deliver>",
         "kernel_process_stack_switch_complete"),
        (0x3400, "stp x29, x30, [sp, #-16]!", "kernel_irq_return_complete"),
        (0x3404, "bl 0x3000 <kernel_process_stack_switch_complete>",
         "kernel_irq_return_complete"),
        (0x3408, "msr DAIFClr, #0x2", "kernel_irq_return_complete"),
        (0x340C, "bl 0x3c00 <kernel_net_retransmit_pass>",
         "kernel_irq_return_complete"),
        (0x3410, "msr DAIFSet, #0x2", "kernel_irq_return_complete"),
        (0x3414, "ldp x29, x30, [sp], #16", "kernel_irq_return_complete"),
        (0x3418, "ret", "kernel_irq_return_complete"),
    ]
    CASES.note()
    if checker.check_process_stack_handoff_hook(handoff_ok):
        print("FAIL kernel-asm-alignment control: valid stack handoff failed")
        return 1

    # GitHub issue #846: only the interrupt return reaches the pass.
    CASES.note()
    syscall_pass = handoff_ok + [
        (0x3804, "bl 0x3c00 <kernel_net_retransmit_pass>",
         "kernel_signal_return_deliver")]
    failures = checker.check_process_stack_handoff_hook(syscall_pass)
    if len(failures) != 1 or "every syscall" not in failures[0]:
        print("FAIL kernel-asm-alignment control: a syscall return reaching "
              "the retransmit pass passed")
        return 1

    CASES.note()
    direct_hook = [
        (address, "bl 0x3000 <kernel_process_stack_switch_complete>", fn)
        if address == 0x200C else (address, text, fn)
        for address, text, fn in handoff_ok]
    failures = checker.check_process_stack_handoff_hook(direct_hook)
    if len(failures) != 1 or "el0_irq_entry does not" not in failures[0]:
        print("FAIL kernel-asm-alignment control: an interrupt return "
              "without the retransmit wrapper passed")
        return 1

    CASES.note()
    no_pass = [item for item in handoff_ok if item[0] != 0x340C]
    failures = checker.check_process_stack_handoff_hook(no_pass)
    if len(failures) != 1 or "kernel_irq_return_complete must" not in failures[0]:
        print("FAIL kernel-asm-alignment control: a wrapper without the "
              "pass passed")
        return 1

    CASES.note()
    no_remask = [item for item in handoff_ok if item[0] != 0x3410]
    failures = checker.check_process_stack_handoff_hook(no_remask)
    if len(failures) != 1 or "without setting DAIF.I again" not in failures[0]:
        print("FAIL kernel-asm-alignment control: a wrapper returning "
              "unmasked after the pass passed")
        return 1

    CASES.note()
    missing = checker.check_process_stack_handoff_hook(
        [item for item in handoff_ok if item[2] != "el0_context_resume"])
    if len(missing) != 1 or "el0_context_resume is absent" not in missing[0]:
        print("FAIL kernel-asm-alignment control: missing return path passed")
        return 1

    CASES.note()
    mask_before_select = list(handoff_ok)
    mask_before_select[4], mask_before_select[5] = (
        mask_before_select[5], mask_before_select[4])
    if checker.check_process_stack_handoff_hook(mask_before_select):
        print("FAIL kernel-asm-alignment control: safe mask-first handoff failed")
        return 1

    CASES.note()
    hook_before_select = list(handoff_ok)
    hook_before_select[4], hook_before_select[6] = (
        hook_before_select[6], hook_before_select[4])
    failures = checker.check_process_stack_handoff_hook(hook_before_select)
    if len(failures) != 1 or "does not select" not in failures[0]:
        print("FAIL kernel-asm-alignment control: hook before selection passed")
        return 1

    CASES.note()
    missing_mask = [item for item in handoff_ok
                    if item[:2] != (0x2104, "msr DAIFSet, #0x2")]
    failures = checker.check_process_stack_handoff_hook(missing_mask)
    if len(failures) != 1 or "IRQs remain masked" not in failures[0]:
        print("FAIL kernel-asm-alignment control: unmasked handoff passed")
        return 1

    CASES.note()
    unmasked_before_hook = list(handoff_ok)
    unmasked_before_hook.insert(
        6, (0x2106, "msr DAIFClr, #0x2", "el0_context_resume"))
    failures = checker.check_process_stack_handoff_hook(unmasked_before_hook)
    if len(failures) != 1 or "IRQs remain masked" not in failures[0]:
        print("FAIL kernel-asm-alignment control: intervening unmask passed")
        return 1

    capture = []
    for entry, context in zip(checker.STOP_ENTRIES, ("xzr", "x0")):
        for index, instruction in enumerate(("msr DAIFSet, #0xf", "mov x2, x30",
                f"mov x1, {context}", "mov x0, #0x1",
                "b 0x5000 <kernel_invariant_evidence>")):
            capture.append((0x4000 + len(capture) * 4, instruction, entry))
    capture.append((0x6000, "bl 0x4000 <kernel_invariant_stop>", "caller"))
    CASES.note()
    assert not checker.check_invariant_stop_capture(capture)
    for offset, replacement in ((1, "mov x2, xzr"),
                                (0, "bl 0x5000 <kernel_invariant_evidence>"),
                                (10, "b 0x4000 <kernel_invariant_stop>")):
        mutated = list(capture)
        address, _, function = mutated[offset]
        mutated[offset] = (address, replacement, function)
        CASES.note()
        assert checker.check_invariant_stop_capture(mutated), replacement

    virtqueue_order_controls()
    xhci_event_order_controls()
    check_ext2_reader_drop_controls()
    check_stack_cache_dispatch_controls()
    check_stack_retirement_controls()
    check_crash_snapshot_output_controls()
    check_identity_table_publication_controls()
    check_user_l3_retirement_controls()
    check_owned_user_l3_retirement_controls()
    check_close_slot_frame_controls()
    report_pass(
        "kernel-asm-alignment controls",
        "A-bit clear accepted and set rejected; both physical stack-handoff "
        "paths select the returned frame and call with IRQs masked; a syscall return "
        "reaching the TCP retransmit pass, a cache hit reaching the fresh mapper, "
        "a mapped stack release bypassing its broadcast, a boot identity-table "
        "return bypassing its post-write barrier, and an L3 return "
        "bypassing its ASID guard, a reader drop bypassing its decrement/barrier, "
        "a crash output lacking its exact extent, a virtqueue without the barrier "
        "before avail.idx (#2047) or after used.idx (#2484), or an xHCI event taken "
        "before its Cycle bit (#2492) are refused; both close-caller "
        "debug frame shapes are accepted and four weakened ones refused",
        cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
