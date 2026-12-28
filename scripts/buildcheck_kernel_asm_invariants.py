#!/usr/bin/env python3
# Static, hardware-free regression guard for two real bugs found on real
# RPi5 hardware in the same session (GitHub issues #229 and #231), both of
# which live in hand-written AArch64 assembly the .tkb type system cannot
# see into. Disassembles the already-built kernel.elf and checks the exact
# instruction-level invariant each bug's fix depends on, instead of relying
# on a human reviewer to remember a checklist (see AGENTS.md's "Every eret
# that returns to EL0 must mask DAIF.I..." entry) or on a probabilistic
# real-hardware race to reproduce. No board, no QEMU, no probabilistic
# timing -- this either finds the exact bytes or it doesn't.
#
# Deliberately does NOT add anything to the shipped kernel image itself
# (no new .S, no new .tkb): growing the hand-written-assembly surface to
# guard hand-written assembly was tried in this same session and rejected
# after the "robust" version of that idea (a PC-relative absolute-address
# lookup inside a payload that gets copied to a different execution
# address) was itself nearly shipped with a wrong address computation --
# a live demonstration of exactly the review burden this script exists to
# avoid growing further.
#
# Exit code only (0 = pass, 1 = fail); intended to run as part of
# `make kernelbuild-rpi5`, right after the ELF is linked.

import os
import re
import subprocess
import sys
from pathlib import Path

from pass_line import report_pass

LLVM_OBJDUMP = "llvm-objdump-20"

# GitHub issue #231: kernel/arch/arm64/mm/mmu.tkb's init_root() (originally
# mmu.S's INIT_ROOT macro, textually duplicated once per root) is now one
# shared function, called twice (kernel_l1_0, kernel_l1_1 -- both cores'
# page-table roots) rather than compiled twice -- issue #226 preferred a
# real shared function over duplicated assembly, the same call #224 already
# made for kernel_mmu_activate. Its BODY writes the kernel .text identity
# block descriptor once (must carry UXN, bit 54, so EL0 can never fetch
# kernel .text) and the device-MMIO 1GB block descriptor twice, once per
# loop (64:65 and 124:127; must carry UXN+PXN, bits 54+53, since nothing
# should ever execute from device memory at either EL) -- 1 and 2
# occurrences respectively in the compiled function today (not 2 and 4:
# that would double-count what is now shared code, not two copies). Exact
# counts, not just "at least one", so silently dropping ONE of the two
# device-block sites (e.g. someone "simplifies" a loop and forgets the
# immediate) is caught too, not just losing both.
#
# Checked by reconstructing the full 64-bit value each `orr`/`movk`/`movz`
# instruction contributes, not by matching one specific instruction shape:
# issue #226 moved this construction from hand-written mmu.S (which always
# spelled it as a separate `mov`+`orr` because that assembly was written in
# two explicit steps) into .tkb, where `0x705 | UXN_BIT` is a compile-time
# constant expression the compiler is free to fold into a single `movk`-
# loaded literal instead -- an equally correct, equally intentional
# lowering choice that a check hardcoded to expect `orr` specifically would
# wrongly flag as a regression.
# GitHub issue #237 (QEMU port): the device-MMIO loop(s) moved out of
# init_root() itself into a per-platform platform_mmu_init_device_blocks()
# (kernel/platform/<target>/mmu_layout.tkb), since RPi5 and QEMU need
# different L1 index sets there (see that file's own header). The expected
# occurrence count is genuinely platform-specific -- RPi5 keeps its
# original two disjoint loops (64:65, 124:127), QEMU has one -- so it is
# now a required CLI argument instead of a hardcoded constant; each
# kernelbuild-<target> Makefile rule passes its own platform's count.
UXN_ONLY = 1 << 54
UXN_AND_PXN = (1 << 54) | (1 << 53)
EXPECTED_UXN_ONLY_COUNT = 1
# GitHub issue #1032: the kernel identity is no longer one init_root block
# but a shared L2/L3 pair built by this function. Its text pages carry UXN
# only (0x787, read-only, EL1-executable); every other block and page
# carries UXN+PXN. One constant of each, as built today.
# GitHub issue #1032 point 5: the L3 pages are filled by one helper,
# mmu_init_identity_l3, for the text block and the stack blocks alike.
KERNEL_IDENTITY_FUNCTIONS = {"mmu_init_kernel_identity_tables", "mmu_init_identity_l3"}
KERNEL_IDENTITY_FUNCTION = "mmu_init_kernel_identity_tables or mmu_init_identity_l3"
# Two since #1032 point 5: the 2 MiB blocks in one function, the 4 KiB
# pages in the L3 helper.
EXPECTED_IDENTITY_UXN_AND_PXN_COUNT = 2
DEVICE_BLOCK_FUNCTIONS = {"init_root", "platform_mmu_init_device_blocks"}

ORR_IMM_RE = re.compile(r"^orr\s+x\d+,\s*x\d+,\s*#(0x[0-9a-f]+)$")
MOV_IMM_SHIFT_RE = re.compile(
    r"^mov[kz]\s+x\d+,\s*#(0x[0-9a-f]+),\s*lsl\s*#(\d+)$")
MOV_IMM_RE = re.compile(r"^mov[kz]\s+x\d+,\s*#(0x[0-9a-f]+)$")


def contributed_bits(text):
    """The full 64-bit value this one instruction ORs/loads in, if any."""
    m = ORR_IMM_RE.match(text)
    if m:
        return int(m.group(1), 16)
    m = MOV_IMM_SHIFT_RE.match(text)
    if m:
        return int(m.group(1), 16) << int(m.group(2))
    m = MOV_IMM_RE.match(text)
    if m:
        return int(m.group(1), 16)
    return None

# GitHub issue #229: every eret that returns to EL0 (i.e. is preceded by a
# write to ELR_EL1/SPSR_EL1, as opposed to el2_drop_to_el1's one-time
# cold-boot ELR_EL2/SPSR_EL2 drop) must have DAIF.I masked somewhere in the
# instructions immediately before it. EXC_CONTEXT_RESTORE's own body
# (kernel/arch/arm64/kernel/exception_context.inc) is exactly 42
# instructions from its first `msr ELR_EL1` through the caller's own
# "add sp, ...; eret" tail (verified directly against the disassembly, not
# estimated -- an earlier ~35-instruction guess left this window a few
# instructions short and let a re-broken build through silently). 64 gives
# comfortable margin without reaching back far enough to false-pass on an
# unrelated DAIFClr/DAIFSet earlier in the same function (el0_sync_entry
# unmasks DAIF.I near its top for issue #187's reasons, then masks again at
# its own eret much later -- the window must not blur those two together).
# This is ALSO scoped to same-function instructions only (see
# check_eret_daif_mask below) for the same reason: two unrelated functions
# landing close together in the final linked .text must not let one
# function's DAIFSet credit a different function's eret.
DAIF_WINDOW = 64

INSN_RE = re.compile(r"^\s*([0-9a-f]+):\s+[0-9a-f]{8}\s+(.*)$")
SYMBOL_RE = re.compile(r"^([0-9a-f]+) <([^>]+)>:$")


def objdump_lines(elf_path):
    out = subprocess.run(
        [LLVM_OBJDUMP, "-d", elf_path],
        check=True, capture_output=True, text=True,
    ).stdout
    return out.splitlines()


def parse_instructions(lines):
    """Returns a flat list of (address:int, mnemonic_line:str, function:str)."""
    insns = []
    current_fn = "?"
    for line in lines:
        m = SYMBOL_RE.match(line)
        if m:
            current_fn = m.group(2)
            continue
        m = INSN_RE.match(line)
        if m:
            addr = int(m.group(1), 16)
            insns.append((addr, m.group(2).strip(), current_fn))
    return insns


def check_uxn(insns, expected_uxn_and_pxn_count):
    failures = []
    # Scoped to init_root()/platform_mmu_init_device_blocks() specifically:
    # UXN+PXN together (0x60 << 48) is NOT a signature unique to the
    # device-MMIO block descriptors -- it is also exactly USER_RW_XN_FLAGS,
    # the ordinary read-write-execute-never permission bits kernel/mm/
    # address_space.tkb applies to every regular user data/heap/stack page,
    # so scanning the whole kernel.elf for that bit pattern finds it in a
    # dozen unrelated functions (map_user_data, map_user_stack,
    # user_page_writable, ...). Only these two functions' own instructions
    # are relevant to this check.
    root_insns = [(a, t) for a, t, fn in insns
                  if fn in KERNEL_IDENTITY_FUNCTIONS]
    device_insns = [
        (a, t) for a, t, fn in insns if fn in DEVICE_BLOCK_FUNCTIONS
    ]
    bits = [contributed_bits(t) for _, t in root_insns]
    device_bits = [contributed_bits(t) for _, t in device_insns]
    count_uxn_only = sum(1 for b in bits if b == UXN_ONLY)
    count_uxn_and_pxn = sum(1 for b in device_bits if b == UXN_AND_PXN)
    if not root_insns:
        failures.append(
            "issue #231 regression: no instructions found in a function "
            "named '%s' -- kernel/arch/arm64/mm/mmu.tkb's page-table "
            "construction function was renamed or removed, and this check "
            "was not updated to match" % KERNEL_IDENTITY_FUNCTION
        )
    if not device_insns:
        failures.append(
            "issue #231/#237 regression: no instructions found in any of %s "
            "-- the device-MMIO block construction was renamed, removed, or "
            "moved to a differently-named function, and this check was not "
            "updated to match" % sorted(DEVICE_BLOCK_FUNCTIONS)
        )
    count_identity_xn = sum(1 for b in bits if b == UXN_AND_PXN)
    if root_insns and count_identity_xn != EXPECTED_IDENTITY_UXN_AND_PXN_COUNT:
        failures.append(
            "issue #1032 regression: expected %d occurrence(s) of the "
            "UXN+PXN bits (0x%x) inside %s, found %d -- the kernel "
            "identity's data blocks and pages must be execute-never at both "
            "ELs" % (EXPECTED_IDENTITY_UXN_AND_PXN_COUNT, UXN_AND_PXN,
                     KERNEL_IDENTITY_FUNCTION, count_identity_xn)
        )
    if count_uxn_only != EXPECTED_UXN_ONLY_COUNT:
        failures.append(
            "issue #231 regression: expected %d occurrence(s) of an "
            "instruction contributing the kernel identity block's UXN-only "
            "bit (0x%x) inside %s(), found %d -- the kernel text pages "
            "(0x787) must OR in UXN (bit 54)"
            % (EXPECTED_UXN_ONLY_COUNT, UXN_ONLY, KERNEL_IDENTITY_FUNCTION,
               count_uxn_only)
        )
    if count_uxn_and_pxn != expected_uxn_and_pxn_count:
        failures.append(
            "issue #231/#237 regression: expected %d occurrence(s) of an "
            "instruction contributing the device-MMIO block's UXN+PXN bits "
            "(0x%x) inside %s, found %d -- this platform's device block(s) "
            "(0x401 descriptors) must OR in UXN+PXN (bits 54+53)"
            % (expected_uxn_and_pxn_count, UXN_AND_PXN,
               sorted(DEVICE_BLOCK_FUNCTIONS), count_uxn_and_pxn)
        )
    return failures


def check_eret_daif_mask(insns):
    failures = []
    for i, (addr, text, fn) in enumerate(insns):
        if not text.startswith("eret"):
            continue
        # Scoped to same-function instructions only: two unrelated
        # functions laid out close together in the final linked .text (a
        # link-order accident, not a code relationship) must not let one
        # function's DAIFSet credit a completely different function's eret.
        # kernel_secondary_entry's own one-time cold-boot DAIFSet doing
        # exactly this to el1_current_irq_entry's eret, purely because the
        # two happened to land within DAIF_WINDOW raw instructions of each
        # other, is what caught this the first time this check was written.
        start = i
        while start > 0 and insns[start - 1][2] == fn:
            start -= 1
        start = max(start, i - DAIF_WINDOW)
        window = insns[start:i]
        has_elr_el1 = any(
            re.match(r"^msr\s+ELR_EL1,", t) for _, t, _ in window
        )
        if not has_elr_el1:
            # Not an EL0 return (e.g. el2_drop_to_el1's one-time cold-boot
            # ELR_EL2/SPSR_EL2 drop) -- DAIF.I masking is not this bug's
            # concern here.
            continue
        has_daifset = any(
            re.match(r"^msr\s+DAIFSet,", t) for _, t, _ in window
        )
        if not has_daifset:
            failures.append(
                "issue #229 regression: eret at 0x%x in %s() returns to EL0 "
                "(writes ELR_EL1) but no `msr DAIFSet` found in the "
                "preceding %d instructions -- an interrupt taken between "
                "the ELR_EL1/SPSR_EL1 writes and this eret can drop EL0 "
                "into kernel .text (see HISTORY.md's issue #229 entry and "
                "AGENTS.md's \"Every eret that returns to EL0...\" entry)"
                % (addr, fn, DAIF_WINDOW)
            )
    return failures



# GitHub issues #445/#450: the pool lock has to be ATOMIC, and reading the
# source is not evidence that it is one. Replacing compare-exchange in
# spin_trylock with a plain store leaves a lock that takes and releases
# correctly, passes a take/release smoke test, and excludes nothing --
# that exact substitution was made deliberately while writing
# linux_user/spinlock, and only the "a second attempt must fail" line
# caught it. This check catches the same substitution in the shipped
# kernel, where there is no second thread to notice.
#
# Two accepted forms rather than one instruction, because WHICH one is the
# backend's choice from --cpu and both are required: ARMv8.0 (cortex-a53,
# QEMU virt) has no LSE and gets ldaxr/stxr, while ARMv8.2 (cortex-a76,
# RPi5) gets the single-instruction casa. This is also the round-trip test
# for the project-local LLVMBuildAtomicCmpXchg OCaml bridge.


def check_spinlock_is_atomic(insns, elf_path):
    failures = []
    seen = {}
    for _, text, fn in insns:
        if fn in ("spin_trylock", "spin_unlock"):
            seen.setdefault(fn, []).append(text)

    body = seen.get("spin_trylock")
    if body is None:
        # Not an error on a build that does not link the lock at all; a
        # build that does and has lost the function is caught below by
        # spin_unlock, and a build with neither has no pool lock to guard.
        pass
    elif "qemu" in elf_path:
        if not any(t.startswith("ldaxr") for t in body) or not any(
                t.startswith("stxr") for t in body):
            failures.append(
                "QEMU spin_trylock is not the cortex-a53 ldaxr/stxr "
                "compare-exchange loop"
            )
    elif "rpi5" in elf_path and not any(t.startswith("casa") for t in body):
        failures.append(
            "RPi5 spin_trylock is not the cortex-a76 casa selected by LLVM"
        )

    body = seen.get("spin_unlock")
    if body is not None and not any(t.startswith("stlr") for t in body):
        failures.append(
            "spin_unlock contains no stlr: releasing with a plain store lets "
            "the next holder observe this core's writes out of order, which "
            "is the ordering the lock exists to provide"
        )
    return failures


# GitHub issue #480: Takibi's AArch64 backend permits LLVM to combine
# naturally aligned scalar accesses into pair/vector instructions. That is
# valid for the kernel's Normal memory only while SCTLR_EL1.A is clear. The
# pre-MMU Device-memory window is stricter regardless of A and retains exact
# object-alignment guards; this check pins the other half of the contract so a
# future boot edit cannot enable alignment checking underneath unchanged
# generated code.
SCTLR_WRITE_RE = re.compile(r"^msr\s+SCTLR_EL1,\s*x(\d+)$")
AND_IMM_RE = re.compile(
    r"^and\s+[wx](\d+),\s*[wx]\d+,\s*#(0x[0-9a-f]+|\d+)$")
BIC_IMM_RE = re.compile(
    r"^bic\s+[wx](\d+),\s*[wx]\d+,\s*#(0x[0-9a-f]+|\d+)$")
DEST_REG_RE = re.compile(r"^[a-z0-9.]+\s+[wx](\d+)(?:,|$)")
NO_GPR_DEST_RE = re.compile(
    r"^(?:b(?:\.[a-z]+)?|bl|br|blr|cbnz|cbz|cmp|cmn|ret|str|stp|stlr|"
    r"stlxr|stur|tbz|tbnz|msr)\b"
)


AND_REG_RE = re.compile(r"^and\s+[wx](\d+),\s*[wx]\d+,\s*[wx](\d+)$")


def register_constants(texts):
    """Each register's constant as mov/movk build it, in program order."""
    consts = {}
    for text in texts:
        text = text.split("//")[0].strip()
        m = CONST_MOV_RE.match(text)
        if m:
            consts[m.group(1)] = (int(m.group(2), 0)
                                  << int(m.group(3) or 0)) & (2**64 - 1)
            continue
        m = CONST_MOVK_RE.match(text)
        if m:
            shift = int(m.group(3) or 0)
            old = consts.get(m.group(1), 0) & ~(0xFFFF << shift)
            consts[m.group(1)] = old | (int(m.group(2), 0) << shift)
    return consts


def sctlr_and_mask(body, write_index, target_reg, producer):
    """The AND mask the SCTLR_EL1 write's value last went through, or None.

    An AND immediate, a BIC immediate (as its complement), or, since
    #1032 clears two non-adjacent bits that no logical immediate encodes,
    an AND with a register whose constant mov/movk built earlier.
    """
    if producer is None:
        return None
    producer = producer.split("//")[0].strip()
    match_and = AND_IMM_RE.match(producer)
    if match_and and match_and.group(1) == target_reg:
        return int(match_and.group(2), 0)
    match_bic = BIC_IMM_RE.match(producer)
    if match_bic and match_bic.group(1) == target_reg:
        return ~int(match_bic.group(2), 0) & (2**64 - 1)
    match_reg = AND_REG_RE.match(producer)
    if match_reg and match_reg.group(1) == target_reg:
        consts = register_constants(text for _, text in body[:write_index])
        if match_reg.group(2) in consts:
            return consts[match_reg.group(2)]
    return None


def check_sctlr_allows_normal_memory_unaligned_access(insns):
    failures = []
    body = [(addr, text) for addr, text, fn in insns
            if fn == "kernel_mmu_activate"]
    if not body:
        return [
            "issue #480 regression: no kernel_mmu_activate instructions "
            "found, so the SCTLR_EL1.A alignment policy is unverified"
        ]

    writes = [(i, addr, text, SCTLR_WRITE_RE.match(text))
              for i, (addr, text) in enumerate(body)
              if SCTLR_WRITE_RE.match(text)]
    if len(writes) != 1:
        return [
            "issue #480 regression: expected exactly one SCTLR_EL1 write "
            "in kernel_mmu_activate, found %d" % len(writes)
        ]

    write_index, write_addr, _, write_match = writes[0]
    target_reg = write_match.group(1)
    producer = None
    for _, text in reversed(body[:write_index]):
        # Stores name their source register first. They preserve that
        # register and may appear here in debug builds when LLVM spills the
        # value for DWARF, so they are not a definition that stops the search.
        if NO_GPR_DEST_RE.match(text):
            continue
        dest = DEST_REG_RE.match(text)
        if dest and dest.group(1) == target_reg:
            producer = text
            break

    clears_a = False
    mask = sctlr_and_mask(body, write_index, target_reg, producer)
    if mask is not None:
        clears_a = mask & (1 << 1) == 0

    if not clears_a:
        failures.append(
            "issue #480 regression: SCTLR_EL1 write at 0x%x is not "
            "immediately fed by an AND/BIC that clears SCTLR_EL1.A (bit 1); "
            "the AArch64 backend may emit pair/vector accesses aligned only "
            "to their scalar elements" % write_addr
        )
    return failures



# GitHub issue #1032: SCTLR_EL1.WXN (bit 19) makes every writable mapping
# execute-never at EL1 and EL0, so code written into a data page can never
# run. The one SCTLR_EL1 write in kernel_mmu_activate must OR it in. LLVM
# folds the source's constant bits into one register built by mov/movk (or
# an orr immediate), so this reconstructs each register's constant from
# those and collects every bit an `orr` contributes before the write.
SCTLR_WXN = 1 << 19
CONST_MOV_RE = re.compile(
    r"^mov[z]?\s+[wx](\d+),\s*#(-?0x[0-9a-f]+|-?\d+)(?:,\s*lsl\s*#(\d+))?$")
CONST_MOVK_RE = re.compile(
    r"^movk\s+[wx](\d+),\s*#(0x[0-9a-f]+|\d+)(?:,\s*lsl\s*#(\d+))?$")
ORR_REG_RE = re.compile(r"^orr\s+[wx]\d+,\s*[wx](\d+),\s*[wx](\d+)$")
ORR_ANY_IMM_RE = re.compile(
    r"^orr\s+[wx]\d+,\s*[wx]\d+,\s*#(0x[0-9a-f]+|\d+)$")


def check_sctlr_sets_wxn(insns):
    body = [text.split("//")[0].strip() for _, text, fn in insns
            if fn == "kernel_mmu_activate"]
    writes = [i for i, text in enumerate(body) if SCTLR_WRITE_RE.match(text)]
    if len(writes) != 1:
        return [
            "issue #1032 regression: expected exactly one SCTLR_EL1 write in "
            "kernel_mmu_activate, found %d, so SCTLR_EL1.WXN is unverified"
            % len(writes)
        ]
    consts = {}
    ored = 0
    for text in body[:writes[0]]:
        m = CONST_MOV_RE.match(text)
        if m:
            consts[m.group(1)] = (int(m.group(2), 0)
                                  << int(m.group(3) or 0)) & (2**64 - 1)
            continue
        m = CONST_MOVK_RE.match(text)
        if m:
            shift = int(m.group(3) or 0)
            old = consts.get(m.group(1), 0) & ~(0xFFFF << shift)
            consts[m.group(1)] = old | (int(m.group(2), 0) << shift)
            continue
        m = ORR_ANY_IMM_RE.match(text)
        if m:
            ored |= int(m.group(1), 0)
            continue
        m = ORR_REG_RE.match(text)
        if m:
            ored |= consts.get(m.group(1), 0) | consts.get(m.group(2), 0)
    if ored & SCTLR_WXN == 0:
        return [
            "issue #1032 regression: no orr before the SCTLR_EL1 write in "
            "kernel_mmu_activate contributes SCTLR_EL1.WXN (bit 19); a "
            "writable kernel or user page could be executed"
        ]
    return []


# GitHub issue #1032: SCTLR_EL1.SPAN (bit 23) must be clear so every
# exception taken to EL1 sets PSTATE.PAN; with it set (its reset value) a
# syscall from EL0 would enter with PAN as EL0 left it, clear, and every
# EL1 access to user memory would succeed outside a user_access window.
SCTLR_SPAN = 1 << 23


def check_sctlr_clears_span(insns):
    body = [(addr, text.split("//")[0].strip()) for addr, text, fn in insns
            if fn == "kernel_mmu_activate"]
    writes = [(i, SCTLR_WRITE_RE.match(text)) for i, (_, text)
              in enumerate(body) if SCTLR_WRITE_RE.match(text)]
    if len(writes) != 1:
        return [
            "issue #1032 regression: expected exactly one SCTLR_EL1 write in "
            "kernel_mmu_activate, found %d, so SCTLR_EL1.SPAN is unverified"
            % len(writes)
        ]
    write_index, match = writes[0]
    target_reg = match.group(1)
    producer = None
    for _, text in reversed(body[:write_index]):
        if NO_GPR_DEST_RE.match(text):
            continue
        dest = DEST_REG_RE.match(text)
        if dest and dest.group(1) == target_reg:
            producer = text
            break
    mask = sctlr_and_mask(body, write_index, target_reg, producer)
    if mask is None or mask & SCTLR_SPAN:
        return [
            "issue #1032 regression: the SCTLR_EL1 write in "
            "kernel_mmu_activate is not fed by an AND that clears "
            "SCTLR_EL1.SPAN (bit 23); an exception from EL0 would enter EL1 "
            "with PAN clear"
        ]
    return []


# GitHub issue #1032: PSTATE.PAN is written only by the three
# user-access leaves in user_entry.S: cleared (MSR PAN, #0) only in
# user_access_open, set (MSR PAN, #1) only in user_access_close and
# user_access_pan_enable_asm. Their Takibi callers are fixed by
# scripts/allowed_callers.tsv; this pins the instructions themselves, so a
# PAN write cannot appear anywhere else in the linked kernel.
PAN_WRITE_RE = re.compile(r"^msr\s+PAN,\s*#(0x[0-9a-f]+|\d+)$", re.IGNORECASE)
PAN_WRITERS = {"0": {"user_access_open"},
               "1": {"user_access_close", "user_access_pan_enable_asm"}}


def check_pan_writes(insns):
    failures = []
    seen = {"user_access_open": 0, "user_access_close": 0,
            "user_access_pan_enable_asm": 0}
    for addr, text, fn in insns:
        m = PAN_WRITE_RE.match(text.split("//")[0].strip())
        if not m:
            continue
        if fn not in PAN_WRITERS.get(str(int(m.group(1), 0)), set()):
            failures.append(
                "issue #1032 regression: PSTATE.PAN write `%s` at 0x%x in %s, "
                "outside the user-access leaves" % (text.strip(), addr, fn))
        else:
            seen[fn] += 1
    for fn, count in seen.items():
        if count != 1:
            failures.append(
                "issue #1032 regression: expected one PSTATE.PAN write in %s, "
                "found %d" % (fn, count))
    return failures


# The kernel compiler's internal memory-frame mode uses only these two
# externally defined leaves. Verify the complete resolved symbol body,
# including the linked instruction words, before accepting a kernel image.
# GitHub issue #2106: the opener starts with an ISB, so the window's accesses
# use every user descriptor this core stored before it. QEMU's TCG cannot show
# its absence; these words are what fails without it.
PAN_LEAF_WORDS = {
    "user_access_open": (0xd5033fdf, 0xd500409f, 0xd65f03c0),
    "user_access_close": (0xd500419f, 0xd65f03c0),
}


def pan_leaf_frame_problems(symbols, instructions):
    failures = []
    for name, expected in PAN_LEAF_WORDS.items():
        matches = symbols.get(name, [])
        if len(matches) != 1:
            failures.append(f"expected one defined PAN function {name}")
            continue
        address, size, kind, binding, visibility, section = matches[0]
        want = 4 * len(expected)
        if (size, kind, binding, visibility) != (want, "FUNC", "GLOBAL", "DEFAULT") or not section.isdigit():
            failures.append(f"PAN leaf {name} must be a strong defined {want}-byte function")
            continue
        if instructions.get(name) != [(address + 4 * i, word) for i, word in enumerate(expected)]:
            failures.append(f"PAN leaf {name} must contain exactly its PAN write and RET"
                            + (", after an ISB (#2106)" if len(expected) == 3 else ""))
    return failures


def check_pan_leaf_frame(elf_path):
    with open(elf_path, "rb") as elf:
        header = elf.read(20)
    if header[:7] != b"\x7fELF\x02\x01\x01" or header[16:20] != b"\x02\x00\xb7\x00":
        return ["PAN leaf frame verification requires a linked little-endian AArch64 ELF"]
    table = subprocess.run(
        ["llvm-readelf-20", "--symbols", "--wide", elf_path], check=True,
        capture_output=True, text=True).stdout
    symbols = {}
    for line in table.splitlines():
        fields = line.split()
        if len(fields) == 8 and fields[7] in PAN_LEAF_WORDS:
            _, address, size, kind, binding, visibility, section, name = fields
            symbols.setdefault(name, []).append(
                (int(address, 16), int(size), kind, binding, visibility, section))
    instructions = {}
    for name, matches in symbols.items():
        size = 4 * len(PAN_LEAF_WORDS[name])
        if len(matches) != 1 or matches[0][1] != size:
            continue
        address = matches[0][0]
        text = subprocess.run(
            [LLVM_OBJDUMP, "-d", f"--start-address={address:#x}",
             f"--stop-address={address + size:#x}", elf_path], check=True,
            capture_output=True, text=True).stdout
        instructions[name] = [(int(addr, 16), int(word, 16)) for addr, word in
            re.findall(r"^\s*([0-9a-f]+):\s+([0-9a-f]{8})\s", text, re.MULTILINE)]
    return pan_leaf_frame_problems(symbols, instructions)


# GitHub issue #451/#449: mutex_acquire must MASK BEFORE IT TAKES.
#
# That order is the entire reason an interrupt handler may take one of
# these locks. Taking first leaves a window where this core holds the lock
# and an interrupt can arrive; a handler wanting the same lock then waits
# for a holder that cannot run until the handler returns, which is a hang
# rather than a delay. The source says so in a comment, and a comment is
# not what the CPU executes -- swapping two adjacent statements would
# compile, pass every single-core test, and hang the first time a handler
# contended.
def check_mutex_masks_before_taking(insns):
    failures = []
    body = [(addr, text) for addr, text, fn in insns if fn == "mutex_acquire"]
    if not body:
        # A build that does not link the lock has nothing to check.
        return failures
    mask_at = None
    take_at = None
    for addr, text in body:
        # Either the mask itself or the function that owns it. GitHub issue
        # #451 moved the DAIF pair behind the same substitution boundary
        # pool_lock lives on, so that a Mutex is host-compilable; the
        # ordering claim is unchanged and mutex_irq_save is checked below to
        # actually mask, so the indirection cannot hollow it out.
        if mask_at is None and ("<disable_irq>" in text
                                or "<mutex_irq_save>" in text):
            mask_at = addr
        if take_at is None and ("<spin_lock>" in text or "<spin_trylock>" in text):
            take_at = addr
    saver = [text for _, text, fn in insns if fn == "mutex_irq_save"]
    # GitHub issue #920: the save is irq_save, which masks only when IRQs were
    # not already masked. It counts only if it reaches both masks: the GIC
    # priority mask and the DAIF fallback. GitHub issue #1288: it holds them
    # itself, one preempt_off region rather than disable_irq's second one.
    irq_save = [text for _, text, fn in insns if fn == "irq_save"]
    irq_save_masks = (any("<irq_priority_mask_write>" in x for x in irq_save)
                      and any("DAIFSet" in x for x in irq_save))
    # GitHub issue #2182: the save makes a linear guard first, in two inline
    # functions that a debug build calls.
    for inner in ("irq_mask_opened", "irq_mask_saved"):
        if any("<%s>" % inner in x for x in saver):
            saver = [text for _, text, fn in insns if fn == inner]
    if saver and not any("<disable_irq>" in x or "DAIFSet" in x
                         or ("<irq_save>" in x and irq_save_masks)
                         for x in saver):
        failures.append(
            "mutex_irq_save does not mask: mutex_acquire calls it where the "
            "interrupt mask is supposed to happen, so the ordering check "
            "below would be checking nothing"
        )
    if mask_at is None:
        failures.append(
            "mutex_acquire neither masks nor calls mutex_irq_save: a lock "
            "that does not mask cannot be taken from an interrupt handler "
            "without hanging against a holder on the same core"
        )
    elif take_at is None:
        failures.append(
            "mutex_acquire calls disable_irq but never spin_lock: it masks "
            "interrupts and takes nothing"
        )
    elif mask_at > take_at:
        failures.append(
            "mutex_acquire takes the lock at 0x%x before masking at 0x%x: "
            "an interrupt arriving in that window, in a handler wanting the "
            "same lock, waits for a holder that cannot run" % (take_at, mask_at)
        )
    return failures


# GitHub issue #446: the whole-TLB invalidate has to be the BROADCAST form.
#
# `tlbi vmalle1` and `tlbi vmalle1is` differ by two characters and by
# whether the other cores hear about it. The one that needs to broadcast is
# mmu_tlb_invalidate_all, which the ASID rollover calls: every live number
# is about to be handed to a different address space, so a core still
# holding entries tagged with the old ones reads another process's memory
# and takes no fault doing it. The one that must NOT is kernel_mmu_activate,
# where a core is discarding its own pre-MMU TLB and no other core has
# anything to discard.
#
# Checked here rather than by reading the source because the wrong one of
# the pair is correct on one core, and the failure it causes on two is
# silent. Source-level review has to notice a missing "is".
TLBI_VMALLE1_RE = re.compile(r"^tlbi\s+vmalle1$")
TLBI_VMALLE1IS_RE = re.compile(r"^tlbi\s+vmalle1is$")


def check_tlb_invalidate_all_is_broadcast(insns):
    failures = []
    seen = {}
    for _, text, fn in insns:
        if fn in ("mmu_tlb_invalidate_all", "kernel_mmu_activate"):
            seen.setdefault(fn, []).append(text)

    body = seen.get("mmu_tlb_invalidate_all")
    if body is None:
        failures.append(
            "mmu_tlb_invalidate_all is not in this image: the ASID rollover "
            "calls it, so a build without it has either lost the rollover or "
            "inlined the invalidate somewhere this check cannot see"
        )
    else:
        if not any(TLBI_VMALLE1IS_RE.match(t) for t in body):
            failures.append(
                "mmu_tlb_invalidate_all emits no `tlbi vmalle1is`: an ASID "
                "rollover that invalidates only the local TLB leaves another "
                "core translating with numbers that have just been reassigned"
            )
        if any(TLBI_VMALLE1_RE.match(t) for t in body):
            failures.append(
                "mmu_tlb_invalidate_all still emits the LOCAL `tlbi vmalle1`: "
                "the broadcast form replaced it, it did not join it"
            )

    body = seen.get("kernel_mmu_activate")
    if body is not None and not any(TLBI_VMALLE1_RE.match(t) for t in body):
        failures.append(
            "kernel_mmu_activate emits no LOCAL `tlbi vmalle1`: a core "
            "turning on its own MMU discards its own stale entries, and "
            "broadcasting that makes every core pay for one core's boot"
        )
    return failures


def timer_tick_sev_problems(body):
    if not body:
        return ["timer_irq_handler is not in this image: every core's tick "
                "enters it (#932), so the tick-SEV check cannot see the tick"]
    if any(text.split()[0] == "sev" for text in body):
        return ["timer_irq_handler emits `sev`: a tick told the other cores "
                "(#1675 removed the core-0 tick broadcast; each core's own "
                "tick wakes its own waiters)"]
    return []


def check_timer_tick_sends_no_sev(insns):
    """GitHub issue #1675: no core's tick notifies another core."""
    failures = []
    nominal = ["bl 0x0 <timer_tick_rearm>", "ret"]
    if timer_tick_sev_problems(nominal):
        failures.append("timer tick SEV control: a tick without sev refused")
    if not timer_tick_sev_problems(nominal[:1] + ["sev"] + nominal[1:]):
        failures.append("timer tick SEV control: a planted sev accepted")
    if not timer_tick_sev_problems([]):
        failures.append("timer tick SEV control: a missing handler accepted")
    body = [text.split("//", 1)[0].strip()
            for _, text, fn in insns if fn == "timer_irq_handler"]
    return failures + timer_tick_sev_problems(body)


def check_process_stack_cache_dispatch(insns):
    """Check direct calls up to root admission; cycles do not prove progress."""
    name = "scheduled_process_alloc_finish"
    body = linked_function_body(insns, name)
    take = linked_calls(body, "scheduled_process_take_spare_stack_run")
    # A process gets a root there, and a thread its leader's (#2373).
    joins = linked_calls(body, "scheduled_process_alloc_resources")
    unknown = ["process stack cache: unrecognized spare result dispatch"]
    if len(take) != 1 or len(joins) != 1:
        return unknown
    take, = take
    join, = joins
    # AAPCS64 x8 supplies the result address. Bind the discriminator load
    # to that same stack slot and its comparison register. Place::Full is 1.
    slot = re.fullmatch(r"add x8, sp, (#0x[0-9a-f]+)", body.get(take - 4, ""))
    tag = re.fullmatch(r"ldr (w[0-9]+), \[sp, (#0x[0-9a-f]+)\]",
                       body.get(take + 4, ""))
    branch = body.get(take + 12, "")
    if (not slot or not tag or slot[1] != tag[2]
            or body.get(take + 8) != f"cmp {tag[1]}, #0x1"
            or not branch.startswith("b.ne ")):
        return unknown
    try:
        miss, = linked_branch_targets(branch)
    except ValueError:
        return unknown

    adopt = set(linked_calls(body, "scheduled_process_adopt_stack_run"))
    allocate = set(linked_calls(body, "page_stack_backing_alloc"))
    mapper = set(linked_calls(body, "mmu_process_stack_map"))

    def trace(entry, hit):
        pending = [(entry, False)]
        seen = set()
        reached = False
        while pending:
            pc, prepared = pending.pop()
            if (pc, prepared) in seen:
                continue
            seen.add((pc, prepared))
            if pc == join:
                if hit:
                    if not prepared:
                        return ["process stack cache: Full bypasses backing adoption"]
                    reached = True
                continue
            text = body.get(pc)
            if not text:
                return ["process stack cache: decoded branch leaves allocation body"]
            if hit and pc in mapper:
                return ["process stack cache: Full reaches fresh stack mapper"]
            if hit and text.startswith("bl "):
                if pc not in adopt or prepared:
                    return ["process stack cache: Full calls outside single backing adoption"]
                prepared = True
            if not hit:
                prepared |= pc in allocate
                if pc in mapper:
                    if not prepared:
                        return ["process stack cache: miss maps before allocating backing"]
                    reached = True
            if text == "ret":
                if hit:
                    return ["process stack cache: Full returns before root admission"]
                continue
            try:
                pending.extend((dest, prepared) for dest in linked_branch_targets(text))
            except ValueError:
                return ["process stack cache: unsupported branch before root admission"]
            if not text.startswith("b "):
                pending.append((pc + 4, prepared))
        if not reached:
            if hit:
                return ["process stack cache: Full misses root admission"]
            return ["process stack cache: miss lacks mapping"]
        return []

    return trace(take + 16, True) + trace(miss, False)


# How a debug build stores x0 to its local: the slot's address is relative to
# sp or to the frame pointer, whichever reaches it (#2567).
SPILL_X0 = re.compile(r"str x0, \[(?:sp|x29)(?:, #0x[0-9a-f]+)?\]")


def check_process_stack_retirement(insns):
    """Check invalidation before mapped-alias reuse, using linked direct edges.

    The source loop bounds and descriptor contents determine which PTEs are
    cleared. Treat loop branches as possible here and enforce the ordering
    of linked writes and invalidation, without inferring loop trip counts.
    """
    release = "mmu_process_stack_release"
    remove = "mmu_process_stack_remove"
    invalidate = "mmu_tlb_invalidate_all"
    write = "mmu_table_entry_write"
    run_free = "page_stack_backing_free"
    table_free = "page_transferred_release_physical"

    body = linked_function_body(insns, invalidate)
    barriers = [text for text in body.values()
                if text.startswith(("dsb ", "tlbi ", "isb"))]
    if barriers != ["dsb ishst", "tlbi vmalle1is", "dsb ish", "isb"] or any(
            linked_transfer(text) for text in body.values() if text != "ret"):
        return ["process stack retirement: expected straight-line broadcast and barriers"]
    if not body or list(body.values())[-1] != "ret" or list(body.values()).count("ret") != 1:
        return ["process stack retirement: expected one return after invalidation"]

    frees = linked_function_body(insns, run_free)
    free_sites = set(linked_calls(frees, "page_free"))
    # The disassembler can include one zero alignment word after this symbol.
    tail = list(frees.items())[-2:]
    if len(tail) == 2 and tail[0][1] == "ret" and tail[1][1] == "udf #0x0":
        del frees[tail[1][0]]
    # The address slot (#1841 slice 20) is empty on arm64. A build without
    # inlining still calls its release once; that must be a leaf with no
    # branch, so it can release nothing.
    slot_sites = linked_calls(frees, "stack_slot_free")
    slot_body = [t for t in linked_function_body(insns, "stack_slot_free").values()
                 if t != "udf #0x0"]
    if slot_sites and (
            len(slot_sites) != 1 or not slot_body or slot_body[-1] != "ret"
            or any(linked_transfer(text) for text in slot_body[:-1])):
        return ["process stack retirement: the address slot release is not one empty leaf"]
    if (len(free_sites) != 7
            or list(frees.values()).count("ret") != 1
            or not frees or list(frees.values())[-1] != "ret"
            or any(linked_transfer(text) for pc, text in frees.items()
                   if text != "ret" and pc not in free_sites
                   and pc not in slot_sites)):
        return ["process stack retirement: expected seven straight-line backing page releases"]

    def trace(name, prerequisite, checked_calls, zero_results=()):
        body = linked_function_body(insns, name)
        if name == release and linked_calls(body, "page_free"):
            return ["process stack retirement: direct backing page release bypasses bundle cleanup"]
        required = {*checked_calls, prerequisite, *zero_results}
        sites = {pc: target for target in required for pc in linked_calls(body, target)}
        if not required.issubset(sites.values()):
            return [f"process stack retirement: {name} lacks a required linked call"]
        # Only an x0 zero test fed by a known lookup can leave before
        # removal. The debug build spills x0 once without changing it, to a
        # slot that it addresses from sp or from the frame pointer.
        spills = set()
        for lookup in zero_results:
            calls = linked_calls(body, lookup)
            if len(calls) != 1:
                return [f"process stack retirement: expected one call to {lookup}"]
            test = calls[0] + 4
            if SPILL_X0.fullmatch(body.get(test, "")):
                spills.add(test)
                test += 4
            if not body.get(test, "").startswith("cbz x0, "):
                return [f"process stack retirement: {lookup} lacks its immediate zero test"]
        pending = [(min(body), False, False)]
        visited = set()
        reached = set()
        while pending:
            pc, completed, result_known_nonzero = pending.pop()
            state = pc, completed, result_known_nonzero
            if state in visited:
                continue
            visited.add(state)
            text = body.get(pc)
            if text is None:
                return [f"process stack retirement: control leaves {name}"]
            called = sites.get(pc)
            reached.add(called)
            if name == remove and called == write and completed:
                return ["process stack retirement: descriptor write after invalidation"]
            if name == release and called in (run_free, table_free) and not completed:
                return [f"process stack retirement: {called} before alias removal"]
            if text == "ret":
                if not completed:
                    return [f"process stack retirement: return from {name} before {prerequisite}"]
                continue
            try:
                branches = linked_branch_targets(text)
            except ValueError:
                return [f"process stack retirement: unsupported branch in {name}"]
            completed = completed or called == prerequisite
            if not (result_known_nonzero and text.startswith("cbz x0, ")):
                pending.extend((destination, completed, False) for destination in branches)
            if not text.startswith("b "):
                pending.append((pc + 4, completed, called in zero_results
                                or (result_known_nonzero and pc in spills)))
        if not set((*checked_calls, prerequisite)).issubset(reached):
            return [f"process stack retirement: required call not reached in {name}"]
        return []

    return (trace(remove, invalidate, (write,))
            + trace(release, remove, (run_free, table_free),
                    ("mmu_process_stack_va", "mmu_process_stack_l3")))


# GitHub issue #477: every exception entry's stack switch must be PER CORE.
#
# The generated entries compute a stack address and `mov sp` to it. With one
# global irq_stack_top that address was the same on every core, so the
# second core's first interrupt landed on the first core's saved frame --
# measured, not theorised: core 1's timer INTID (30) arrived as core 0's
# ELR. The fix adds this core's offset, from TPIDR_EL1, to the address the
# entry already computed.
#
# Checked on emitted instructions because the failure is invisible on one
# core and unattributable on two. A `mov sp, xN` with no `mrs xM, tpidr_el1`
# feeding it is correct on every single-core test that will ever be run.
#
# Deliberately NOT a check that some tpidr_el1 read exists somewhere in the
# function: the question is whether THIS stack switch uses one. So the walk
# pairs them up in order, which also catches an entry that reads the
# register once and then switches stacks twice.
ENTRY_SUFFIXES = ("_irq_entry", "_sync_entry")
MOV_SP_RE = re.compile(r"^mov\s+sp,\s*x(\d+)$")
# llvm-objdump prints system register names in UPPERCASE (the DAIFSet
# check above relies on the same fact).
MRS_TPIDR_RE = re.compile(r"^mrs\s+x(\d+),\s*tpidr_el1$", re.I)
ADD_RE = re.compile(r"^add\s+x(\d+),\s*x(\d+),\s*x(\d+)$")


def check_exception_stacks_are_per_core(insns):
    failures = []
    bodies = {}
    for _, text, fn in insns:
        if fn and fn.endswith(ENTRY_SUFFIXES):
            bodies.setdefault(fn, []).append(text)
    if not bodies:
        failures.append(
            "no exception entry found in this image: the generated entries "
            "are what this checks, and a build without them has either "
            "renamed them or stopped emitting them"
        )
        return failures

    total_switches = 0
    for fn, body in sorted(bodies.items()):
        # Registers currently known to carry this core's offset, and those
        # known to be a per-core stack address derived from it.
        offset_regs = set()
        percore_regs = set()
        switches = 0
        for text in body:
            m = MRS_TPIDR_RE.match(text)
            if m:
                offset_regs.add(m.group(1))
                continue
            m = ADD_RE.match(text)
            if m:
                dst, a, b = m.groups()
                if a in offset_regs or b in offset_regs:
                    percore_regs.add(dst)
                else:
                    percore_regs.discard(dst)
                continue
            m = MOV_SP_RE.match(text)
            if m:
                switches += 1
                # The dispatch's RETURNED sp (x0) is a frame pointer the
                # handler chose, not a stack this entry located, so it is
                # not part of this claim.
                if m.group(1) == "0":
                    continue
                if m.group(1) not in percore_regs:
                    failures.append(
                        "%s switches to a stack in x%s that no tpidr_el1 "
                        "offset was added to: that address is the same on "
                        "every core, so a second core taking this exception "
                        "lands on the first core's frame" % (fn, m.group(1))
                    )
        total_switches += switches
    # Not per entry: el0_sync_entry legitimately switches to nothing, since
    # a syscall runs on the process's own kernel stack. What would be a
    # silent regression is the generator emitting NO stack switch anywhere,
    # which would make every check above pass by having nothing to check.
    if total_switches == 0:
        failures.append(
            "no exception entry switches stacks at all: every check above "
            "passed by finding nothing, which is not the same as passing"
        )
    return failures


# GitHub issue #532: logical Running publication does not prove that the old
# CPU has left a process's physical kernel stack. Both generated paths that
# return to EL0 must call the ownership hook after selecting the returned
# frame as SP, with IRQs masked. `after_switch` is optional language syntax,
# so compiler tests can prove its lowering while still letting a kernel caller
# accidentally omit the key. Check the linked image, which is the contract the
# CPU actually executes.
# GitHub issue #638 stage 8: a tick at EL1 may switch too, so its entry has the
# same boundary, through a hook whose body runs only when the tick switched.
STACK_SWITCH_FUNCTIONS = ("el0_irq_entry", "el0_context_resume",
                          "el1_current_irq_entry")
STACK_SWITCH_HOOK = "kernel_process_stack_switch_complete"
# GitHub issue #846: the interrupt return calls a wrapper that runs the
# hook first and then the TCP retransmit pass; the syscall return calls
# the hook itself, and nothing the hook reaches runs the pass (maintainer,
# 2026-10-24: softirq work at irq_exit, never on the way out of a syscall).
IRQ_RETURN_HOOK = "kernel_irq_return_complete"
RETRANSMIT_PASS = "kernel_net_retransmit_pass"
STACK_SWITCH_CALLS = {
    "el0_irq_entry": IRQ_RETURN_HOOK,
    "el0_context_resume": STACK_SWITCH_HOOK,
    "el1_current_irq_entry": "kernel_irq_el1_return_complete",
}


# The generated declaration is not an expression call in the compiler graph.
# Bind the compiler-owned declaration to the actual linked machine edge.
def check_selected_el0_restore(insns, takibi_object):
    from check_slot_pool_entries import (
        SELECTED_HOOK, SELECTED_RESTORE, SELECTED_RESTORE_FILE,
        selected_restore_declaration,
    )
    from source_scan import code_skeleton
    from struct_layout_gdb import read_structs

    if not any(fn == "el0_context_resume" for _, _, fn in insns):
        return []
    if takibi_object is None:
        return ["selected EL0 restore: compiler-generated switch facts are required"]
    try:
        facts = Path(takibi_object + ".facts/generated-switches.tsv").read_text().splitlines()
        source = Path(SELECTED_RESTORE_FILE).read_text(encoding="ascii")
        layouts = read_structs(takibi_object + ".facts/structs.tsv")
    except OSError as error:
        return [f"selected EL0 restore: cannot read declaration evidence: {error}"]
    layout = layouts.get("SelectedEl0Restore", [])
    if dict(layout) != {"sp": "0", ".size": "8", ".members": "1"} or len(layout) != 3:
        return ["selected EL0 restore: argument must be one stack-pointer word"]
    header = "kind\tfile\tline\tcolumn\tentry\thook"
    if not facts or facts[0] != header:
        return ["selected EL0 restore: invalid generated switch facts header"]
    rows = [line.split("\t") for line in facts[1:]]
    if any(len(row) != 6 for row in rows):
        return ["selected EL0 restore: invalid generated switch fact"]
    declarations = [row for row in rows if row[4] == SELECTED_RESTORE or row[5] == SELECTED_HOOK]
    declared = selected_restore_declaration(code_skeleton(source))
    if declared is None:
        return ["selected EL0 restore: missing unique source declaration"]
    start = declared.start("kind")
    line = source.count("\n", 0, start) + 1
    column = start - source.rfind("\n", 0, start)
    expected = ["restore", SELECTED_RESTORE_FILE, str(line), str(column),
                SELECTED_RESTORE, SELECTED_HOOK]
    if declarations != [expected]:
        return ["selected EL0 restore: compiled declaration does not bind the unique selected hook"]

    _, _, _, _, entry, hook = declarations[0]
    return check_selected_el0_edge(insns, entry, hook)


def check_selected_el0_edge(insns, entry, hook):
    body = [text for _, text, fn in insns if fn == entry]
    prefix = ["msr daifset, #0x2", "mov sp, x0", "mov x0, sp"]
    if (len(body) < 4 or [" ".join(text.lower().split()) for text in body[:3]] != prefix or
            not re.fullmatch(rf"bl\s+.*<{hook}>", body[3])):
        return ["selected EL0 restore: linked hook must follow IRQ masking and SP adoption"]
    for target, caller in ((entry, "kernel_syscall_resume_tail"), (hook, entry)):
        callers = [fn for _, text, fn in insns if re.fullmatch(rf"b(?:l)?\s+.*<{target}>", text)]
        if callers != [caller]:
            return [f"selected EL0 restore: expected sole linked caller {caller} of {target}"]
    return []


def selected_el0_edge_controls():
    from check_slot_pool_entries import SELECTED_HOOK, SELECTED_RESTORE

    entry, hook = SELECTED_RESTORE, SELECTED_HOOK
    caller = "kernel_syscall_resume_tail"
    nominal = [
        (0x1000, "msr DAIFSet, #0x2", entry),
        (0x1004, "mov sp, x0", entry),
        (0x1008, "mov x0, sp", entry),
        (0x100C, f"bl 0x2000 <{hook}>", entry),
        (0x3000, f"bl 0x1000 <{entry}>", caller),
    ]
    if check_selected_el0_edge(nominal, entry, hook):
        return ["selected EL0 restore control: valid linked edge refused"]
    wrong_hook = [*nominal[:3], (0x100C, "bl 0x2000 <alternate_hook>", entry), nominal[-1]]
    other_entry = [*nominal, (0x4000, f"bl 0x2000 <{hook}>", "other_restore")]
    foreign_call = [*nominal, (0x4000, f"bl 0x1000 <{entry}>", "foreign")]
    for control in (wrong_hook, other_entry, foreign_call, nominal[1:]):
        if not check_selected_el0_edge(control, entry, hook):
            return ["selected EL0 restore control: invalid linked edge accepted"]
    return []


def check_process_stack_handoff_hook(insns):
    failures = []
    bodies = {}
    for _, text, fn in insns:
        if fn in STACK_SWITCH_FUNCTIONS:
            bodies.setdefault(fn, []).append(text)

    select_returned_sp = re.compile(r"^mov\s+sp,\s*x0$", re.I)
    mask_irqs = re.compile(r"^msr\s+DAIFSet,\s*#0x2$", re.I)
    unmask_irqs = re.compile(r"^msr\s+DAIFClr,\s*#0x2$", re.I)
    pass_current_sp = re.compile(r"^mov\s+x0,\s*sp$", re.I)
    for fn in STACK_SWITCH_FUNCTIONS:
        hook = STACK_SWITCH_CALLS[fn]
        call_hook = re.compile(r"^bl\s+.*<%s>$" % hook)
        body = bodies.get(fn)
        if body is None:
            failures.append(
                "issue #532 regression: %s is absent, so its process-stack "
                "handoff boundary cannot be verified" % fn)
            continue
        found = False
        for hook_index, text in enumerate(body):
            if not call_hook.match(text):
                continue
            if hook_index == 0 or not pass_current_sp.match(
                    body[hook_index - 1]):
                continue
            before_hook = body[:hook_index - 1]
            selected = any(select_returned_sp.match(item)
                           for item in before_hook)
            mask_indexes = [
                index for index, item in enumerate(before_hook)
                if mask_irqs.match(item)
            ]
            masked = bool(mask_indexes) and not any(
                unmask_irqs.match(item)
                for item in before_hook[mask_indexes[-1] + 1:]
            )
            if selected and masked:
                found = True
                break
        if not found:
            failures.append(
                "issue #532 regression: %s does not select the returned "
                "frame and call %s with its current SP while IRQs remain "
                "masked; another CPU "
                "could acquire the process stack before this CPU leaves it"
                % (fn, hook))
    failures += check_retransmit_pass_placement(expand_arch_wrappers(insns))
    failures += check_signal_delivery_remask(expand_arch_wrappers(insns))
    return failures


# GitHub issue #2738: a signal delivery at a return to EL0 unmasks IRQs
# before it takes the address space's maps lock. The restore that follows a
# return hook writes ELR_EL1 with no DAIFSet of its own, so each hook sets
# DAIF.I again after the delivery returns, before it calls or branches
# anywhere. (The hook, then its delivery.)
SIGNAL_DELIVERY_HOOKS = (
    (STACK_SWITCH_HOOK, "kernel_signal_return_deliver"),
    ("kernel_process_selected_el0_stack_switch_complete",
     "kernel_signal_return_deliver_selected"),
)


def check_signal_delivery_remask(insns):
    failures = []
    mask = re.compile(r"^msr\s+DAIFSet,\s*#0x[2-9a-f]$", re.I)
    leaves = re.compile(r"^(?:bl|blr|br|b|b\.\w+|cbn?z|tbn?z|ret|eret)\b", re.I)
    for hook, delivery in SIGNAL_DELIVERY_HOOKS:
        body = [text for _, text, fn in insns if fn == hook]
        call = re.compile(r"^bl\s+.*<%s>$" % delivery)
        calls = [index for index, text in enumerate(body) if call.match(text)]
        # A hook that is in the image and calls no delivery has it inlined,
        # or has lost it: either way this rule would read nothing.
        if body and not calls:
            failures.append(
                "issue #2738 regression: %s does not call %s, so the mask "
                "after its delivery cannot be read" % (hook, delivery))
        for index in calls:
            following = next((text for text in body[index + 1:]
                              if mask.match(text) or leaves.match(text)), "")
            if not mask.match(following):
                failures.append(
                    "issue #2738 regression: %s does not set DAIF.I again "
                    "after %s, which may unmask IRQs" % (hook, delivery))
    return failures


ORDINARY_SAVE = "arm64_ordinary_context_save"
ORDINARY_RESUME = "arm64_ordinary_context_resume"
ORDINARY_CONTEXT_BYTES = 176
# AAPCS64 callee-saved registers, LR, and the two FP control words. The
# ordinary leaf has a separate ABI from the compiler-generated exception
# restore. Only the typed dispatch may choose which kind of SP to pass.
ORDINARY_CONTEXT_PAIRS = (
    ("x19", "x20"), ("x21", "x22"), ("x23", "x24"),
    ("x25", "x26"), ("x27", "x28"), ("x29", "x30"),
    ("d8", "d9"), ("d10", "d11"), ("d12", "d13"), ("d14", "d15"),
    ("x3", "x4"),  # FPCR, FPSR
)


def ordinary_context_leaf_instructions():
    save = ["msr daifset, #0x2", f"sub sp, sp, #{ORDINARY_CONTEXT_BYTES:#x}"]
    resume = ["msr daifset, #0x2", "mov sp, x0"]
    for index, (first, second) in enumerate(ORDINARY_CONTEXT_PAIRS):
        slot = "[sp]" if index == 0 else f"[sp, #{index * 16:#x}]"
        if (first, second) == ("x3", "x4"):
            save += ["mrs x3, fpcr", "mrs x4, fpsr"]
        save.append(f"stp {first}, {second}, {slot}")
        resume.append(f"ldp {first}, {second}, {slot}")
    # x0 is the checked save destination, x1 the already selected incoming
    # SP, and x5 the already selected architecture landing. No call or SP
    # switch can intervene between saving, publishing, and handing off.
    save += ["mov x2, sp", "stlr x2, [x0]", "mov x0, x1", "br x5"]
    resume += ["msr fpcr, x3", "msr fpsr, x4", "mov x0, x1",
               f"add sp, sp, #{ORDINARY_CONTEXT_BYTES:#x}", "ret"]
    return {ORDINARY_SAVE: save, ORDINARY_RESUME: resume}


CLOSE_SAVE = "close_depart_idle"
CLOSE_RESUME = "arm64_close_context_resume"
CLOSE_PARK = "trial_process_close_park"
# The guard wrapper of the close departure (GitHub issue #2740). An optimized
# build inlines it into the park. A -g build keeps its call.
CLOSE_DEPART = "trial_process_close_depart"


def close_departure_route(insns):
    """The functions from the close park to the save leaf, in call order."""
    if any(fn == CLOSE_DEPART for _, _, fn in insns):
        return (CLOSE_PARK, CLOSE_DEPART, CLOSE_SAVE)
    return (CLOSE_PARK, CLOSE_SAVE)


def close_context_leaf_instructions():
    save = ["msr daifset, #0x2"]
    resume = ["msr daifset, #0x2", "and x0, x0, #0xfffffffffffffffe"]
    for index, (first, second) in enumerate(ORDINARY_CONTEXT_PAIRS):
        offset = "" if index == 0 else f", #{index * 16:#x}"
        if (first, second) == ("x3", "x4"):
            save += ["mrs x3, fpcr", "mrs x4, fpsr"]
        save.append(f"stp {first}, {second}, [x1{offset}]")
        resume.append(f"ldp {first}, {second}, [x0{offset}]")
    save += ["mov x2, sp", "str x2, [x1, #0xb0]", "orr x2, x1, #0x1",
             "stlr x2, [x0]", "b <kernel_idle_block_enter>"]
    resume += ["msr fpcr, x3", "msr fpsr, x4", "ldr x2, [x0, #0xb0]",
               "mov sp, x2", "mov x0, x1", "ret"]
    return {CLOSE_SAVE: save, CLOSE_RESUME: resume}


def check_ordinary_context_leaves(insns):
    expected = ordinary_context_leaf_instructions()
    if any(fn in (CLOSE_SAVE, CLOSE_RESUME) for _, _, fn in insns):
        expected.update(close_context_leaf_instructions())
    bodies = {}
    referenced = set()
    reference = re.compile(r"^(?:b|bl|adr|tbnz)\s+.* <([\w.$]+)>$", re.I)
    for _, text, fn in insns:
        if fn in expected:
            instruction = " ".join(text.split("//", 1)[0].lower().split())
            if fn == CLOSE_SAVE:
                instruction = re.sub(r"^b 0x[0-9a-f]+ <", "b <", instruction)
            bodies.setdefault(fn, []).append(instruction)
        match = reference.match(text)
        if match and match[1] in expected and match[1] != fn:
            referenced.add(match[1])
    if not bodies and not referenced:
        return []

    failures = []
    for name, instructions in expected.items():
        if name not in referenced:
            failures.append(f"ordinary context: {name} has no incoming edge")
        actual = bodies.get(name)
        if actual is None:
            failures.append(f"ordinary context: {name} is missing")
        elif actual != instructions:
            mismatch = next((i for i, (got, want) in
                             enumerate(zip(actual, instructions)) if got != want),
                            min(len(actual), len(instructions)))
            got = actual[mismatch] if mismatch < len(actual) else "<end>"
            want = (instructions[mismatch] if mismatch < len(instructions)
                    else "<end>")
            failures.append(
                f"ordinary context: {name} instruction {mismatch + 1} "
                f"expected {want!r}, got {got!r}")
    return failures


def ordinary_context_leaf_controls():
    expected = ordinary_context_leaf_instructions()
    valid = [(0, f"b 0x100 <{ORDINARY_SAVE}>", "ordinary_dispatch"),
             (4, f"b 0x200 <{ORDINARY_RESUME}>", "ordinary_dispatch")]
    for name, base in ((ORDINARY_SAVE, 0x100), (ORDINARY_RESUME, 0x200)):
        valid += [(base + index * 4, instruction, name)
                  for index, instruction in enumerate(expected[name])]
    without_save = [item for item in valid if item[2] != ORDINARY_SAVE]
    without_edge = valid[1:]
    early_sp = [(addr, "mov sp, x0" if addr == 0x200 else text, name)
                for addr, text, name in valid]
    early_publish = [(addr, "stlr x2, [x0]" if addr == 0x104 else text, name)
                     for addr, text, name in valid]
    cases = (
        ("absent route", [], None),
        ("complete route", valid, None),
        ("missing save", without_save, f"{ORDINARY_SAVE} is missing"),
        ("unused save", without_edge, f"{ORDINARY_SAVE} has no incoming edge"),
        ("SP before mask", early_sp, f"{ORDINARY_RESUME} instruction 1"),
        ("early publication", early_publish, f"{ORDINARY_SAVE} instruction 2"),
    )
    failures = []
    for label, insns, diagnostic in cases:
        problems = check_ordinary_context_leaves(insns)
        if ((diagnostic is None and problems) or
                (diagnostic is not None and
                 not any(diagnostic in problem for problem in problems))):
            failures.append(f"ordinary context control {label}: {problems}")
    return failures



ORDINARY_DEPARTURES = {
    "ordinary_depart_exception": "el0_context_resume",
    "ordinary_depart_idle": "kernel_idle_block_enter",
    "ordinary_depart_ordinary": "ordinary_resume_from_process_asm",
}
ORDINARY_LANDINGS = {
    "ordinary_resume_from_process_asm": 0,
    "ordinary_resume_from_irq_asm": 1,
}
ORDINARY_EDGES = {
    **{name: {"kernel_process_ext2_ordinary_park"} for name in ORDINARY_DEPARTURES},
    "ordinary_depart_idle": {
        "kernel_process_ext2_ordinary_park", "kernel_process_ext2_limited_park",
    },
    "ordinary_resume_from_process_asm": {
        "ordinary_depart_ordinary", "kernel_idle_loop",
        "kernel_syscall_block_return", "kernel_syscall_resume_tail",
    },
    "ordinary_resume_from_irq_asm": {"irq_resume_frame"},
    ORDINARY_SAVE: set(ORDINARY_DEPARTURES),
    ORDINARY_RESUME: set(ORDINARY_LANDINGS),
}
ORDINARY_LINK_TARGET = re.compile(
    r"^(b|bl|adr)\s+(?:(x[0-9]+),\s*)?(0x[0-9a-f]+) <([\w.$]+)(\+[^>]+)?>$"
)


def check_ordinary_context_predecessors(insns):
    """Bind the linked leaves to the typed selectors and fixed local stubs."""
    bodies = {}
    by_address = {}
    edges = {}
    failures = []
    expected_edges = ORDINARY_EDGES.copy()
    if any(fn in (CLOSE_SAVE, CLOSE_RESUME) for _, _, fn in insns):
        route = close_departure_route(insns)
        for caller, target in zip(route, route[1:]):
            expected_edges[target] = {caller}
        expected_edges[CLOSE_RESUME] = set(ORDINARY_LANDINGS)
    for address, text, fn in insns:
        if fn in expected_edges:
            bodies.setdefault(fn, []).append(text)
        if text.startswith(("adr", "b")):
            by_address[address] = text
        match = ORDINARY_LINK_TARGET.fullmatch(text)
        if match:
            target, offset = match[4], match[5]
        else:
            tagged = re.fullmatch(r"tbnz\s+w[0-9]+, #0x[0-9a-f]+, "
                                  r"0x[0-9a-f]+ <([\w.$]+)(\+[^>]+)?>$", text)
            if not tagged:
                continue
            target, offset = tagged.groups()
        if target in expected_edges:
            edges.setdefault(target, set()).add(fn)
            if offset is not None:
                failures.append(f"ordinary context: {fn} targets an interior "
                                f"instruction of {target}")
    if not bodies and not edges:
        return []
    for target, callers in expected_edges.items():
        if edges.get(target, set()) != callers:
            failures.append(f"ordinary context: {target} must be reached from "
                            f"{', '.join(sorted(callers))}")

    for name, target in ORDINARY_DEPARTURES.items():
        body = bodies.get(name, [])
        if len(body) == 2:
            select = ORDINARY_LINK_TARGET.fullmatch(body[0])
            save = ORDINARY_LINK_TARGET.fullmatch(body[1])
            if select and select[1] == "adr" and select[2] == "x5" and save and (
                    save[1] == "b" and save[4] == ORDINARY_SAVE):
                if target == "el0_context_resume":
                    # This reuses the existing exception-resume relocation.
                    # The selected local instruction must branch to it.
                    selected = by_address.get(int(select[3], 16), "")
                    branch = ORDINARY_LINK_TARGET.fullmatch(selected)
                    if branch and branch[1] == "b" and branch[4] == target:
                        continue
                elif select[4] == target and select[5] is None:
                    continue
        failures.append(f"ordinary context: {name} must select {target} "
                        "before entering the save leaf")

    has_close_resume = any(fn == CLOSE_RESUME for _, _, fn in insns)
    for name, tag in ORDINARY_LANDINGS.items():
        body = bodies.get(name, [])
        expected_size = 3 if has_close_resume else 2
        if len(body) == expected_size:
            select = " ".join(body[0].split("//", 1)[0].split())
            if has_close_resume and not re.fullmatch(
                    r"tbnz\s+w0, #0x0, 0x[0-9a-f]+ <arm64_close_context_resume>", body[1]):
                failures.append(f"ordinary context: {name} must select the tagged close resume")
            branch = ORDINARY_LINK_TARGET.fullmatch(body[-1])
            if select == f"mov x1, #{tag:#x}" and branch and (
                    branch[1] == "b" and branch[4] == ORDINARY_RESUME):
                continue
        failures.append(f"ordinary context: {name} must supply its origin "
                        "before entering the resume leaf")
    return failures


def ordinary_context_predecessor_controls():
    valid = [
        (0, "b 0x300 <el0_context_resume>", "el1_resume_probe_run"),
        (4, "adr x5, 0x0 <el1_resume_probe_run>", "ordinary_depart_exception"),
        (8, f"b 0x400 <{ORDINARY_SAVE}>", "ordinary_depart_exception"),
        (12, "adr x5, 0x500 <kernel_idle_block_enter>", "ordinary_depart_idle"),
        (16, f"b 0x400 <{ORDINARY_SAVE}>", "ordinary_depart_idle"),
        (20, "adr x5, 0x1c <ordinary_resume_from_process_asm>",
         "ordinary_depart_ordinary"),
        (24, f"b 0x400 <{ORDINARY_SAVE}>", "ordinary_depart_ordinary"),
        (28, "mov x1, #0x0", "ordinary_resume_from_process_asm"),
        (32, f"b 0x600 <{ORDINARY_RESUME}>", "ordinary_resume_from_process_asm"),
        (36, "mov x1, #0x1", "ordinary_resume_from_irq_asm"),
        (40, f"b 0x600 <{ORDINARY_RESUME}>", "ordinary_resume_from_irq_asm"),
        (44, "bl 0x4 <ordinary_depart_exception>", "kernel_process_ext2_ordinary_park"),
        (48, "bl 0xc <ordinary_depart_idle>", "kernel_process_ext2_ordinary_park"),
        (50, "bl 0xc <ordinary_depart_idle>", "kernel_process_ext2_limited_park"),
        (52, "bl 0x14 <ordinary_depart_ordinary>", "kernel_process_ext2_ordinary_park"),
        (56, "b 0x1c <ordinary_resume_from_process_asm>", "kernel_idle_loop"),
        (68, "b 0x1c <ordinary_resume_from_process_asm>", "kernel_syscall_block_return"),
        (72, "b 0x1c <ordinary_resume_from_process_asm>", "kernel_syscall_resume_tail"),
        (60, "b 0x24 <ordinary_resume_from_irq_asm>", "irq_resume_frame"),
    ]
    if check_ordinary_context_predecessors(valid):
        return ["ordinary context control: complete predecessor set rejected"]
    close_valid = [
        *valid,
        (30, f"tbnz w0, #0x0, 0x700 <{CLOSE_RESUME}>",
         "ordinary_resume_from_process_asm"),
        (38, f"tbnz w0, #0x0, 0x700 <{CLOSE_RESUME}>",
         "ordinary_resume_from_irq_asm"),
        (80, f"bl 0x800 <{CLOSE_SAVE}>", "trial_process_close_park"),
        (0x700, "msr DAIFSet, #0x2", CLOSE_RESUME),
        (0x800, "msr DAIFSet, #0x2", CLOSE_SAVE),
    ]
    close_valid.sort()
    if check_ordinary_context_predecessors(close_valid):
        return ["ordinary context control: complete tagged predecessor set rejected"]
    # The same route with the wrapper out of line.
    wrapped = [item for item in close_valid if item[0] != 80] + [
        (80, f"bl 0x900 <{CLOSE_DEPART}>", CLOSE_PARK),
        (0x900, f"bl 0x800 <{CLOSE_SAVE}>", CLOSE_DEPART),
    ]
    wrapped.sort()
    if check_ordinary_context_predecessors(wrapped):
        return ["ordinary context control: out-of-line close departure rejected"]
    cases = (
        ("unchecked close departure", wrapped + [
            (92, f"bl 0x900 <{CLOSE_DEPART}>", "unrelated_caller"),
        ], f"{CLOSE_DEPART} must be reached from"),
        ("save past the wrapper", wrapped + [
            (96, f"bl 0x800 <{CLOSE_SAVE}>", CLOSE_PARK),
        ], f"{CLOSE_SAVE} must be reached from"),
        ("unchecked close save", close_valid + [
            (84, f"bl 0x800 <{CLOSE_SAVE}>", "unrelated_caller"),
        ], f"{CLOSE_SAVE} must be reached from"),
        ("unchecked close resume", close_valid + [
            (88, f"b 0x700 <{CLOSE_RESUME}>", "unrelated_caller"),
        ], f"{CLOSE_RESUME} must be reached from"),
        ("missing IRQ predecessor", valid[:-1], "must be reached from irq_resume_frame"),
        ("wrong exception target", valid[1:], "must select el0_context_resume"),
        ("direct unchecked restore", valid + [
            (64, f"b 0x600 <{ORDINARY_RESUME}>", "unrelated_caller"),
        ], f"{ORDINARY_RESUME} must be reached from"),
        ("interior restore entry", valid[:-1] + [
            (60, "b 0x28 <ordinary_resume_from_irq_asm+0x4>", "irq_resume_frame"),
        ], "irq_resume_frame targets an interior instruction"),
    )
    failures = []
    for label, insns, diagnostic in cases:
        if not any(diagnostic in problem for problem in
                   check_ordinary_context_predecessors(insns)):
            failures.append(f"ordinary context control: {label} was accepted")
    return failures

CLOSE_SLOT_CALLER = "syscall_close_plain_with_slot"
CLOSE_SLOT_ARGUMENTS = {
    "kernel_process_close_slot_reserve": 1,
    "trial_process_close_park_busy": 0,
    "trial_process_close_park_readers": 1,
}


CLOSE_SLOT_FINALIZER = "syscall_finish_inode_retirement"


def firmware_request_clean_problems(body):
    clean = next((i for i, text in enumerate(body) if text.startswith("dc cvac,")), None)
    invalidate = next((i for i, text in enumerate(body) if text.startswith("dc ivac,")), None)
    if invalidate is None:
        return ["rpi5_firmware_property has no `dc ivac` in this image: the "
                "firmware request check (#2322) cannot see the exchange"]
    if clean is None or clean > invalidate:
        return ["rpi5_firmware_property invalidates its buffer before any "
                "`dc cvac`: the invalidate may discard the request the CPU "
                "just wrote (#2322); keep firmware_request_clean before "
                "dma_begin_rx"]
    return []


def check_firmware_request_cleaned(insns, elf_path):
    """GitHub issue #2322: the RPi5 firmware's property buffer is a request
    and an answer, and dma_begin_rx only invalidates. No boot shows a missing
    clean reliably, so the linked order is checked, in address order."""
    clean, invalidate = "dc cvac, x13", "dc ivac, x13"
    failures = []
    if firmware_request_clean_problems([clean, "dsb ish", invalidate, "dsb sy", invalidate]):
        failures.append("firmware request control: a cleaned request refused")
    for planted in ([invalidate, "dsb sy", invalidate], [invalidate, clean], []):
        if not firmware_request_clean_problems(planted):
            failures.append("firmware request control: an uncleaned request accepted")
    if "rpi5" not in elf_path:
        return failures
    helper = list(linked_function_body(insns, "firmware_request_clean").values())
    body = []
    for text in linked_function_body(insns, "rpi5_firmware_property").values():
        # The debug kernels do not inline the helper: read it at its call.
        called = re.fullmatch(r"bl 0x[0-9a-f]+ <firmware_request_clean>", text)
        body += helper if called else [text]
    return failures + firmware_request_clean_problems(body)


# GitHub issues #2047 and #2550: memory that a device reads while the CPU
# writes it. QEMU's TCG cannot show the order of these stores on an x86-64
# host. The compiler emits it (test_takibi.ml, protocol-live-states); here it
# is read in the linked kernel, after every later optimization. A run of equal
# steps counts once, and the function has no other store outside its frame.
LIVE_KICK = "VirtioAvail_virtio_avail_kick"
LIVE_KICK_STEPS = ["clean", "barrier", "store", "clean", "barrier"]
AVAIL_IDX_STORE_RE = re.compile(r"strh w\d+, \[x\d+, #0x2\]")
LIVE_STORE_STEPS = ["store", "clean", "barrier"]
# Each function that stores into a table, and the generated store in it, which
# the debug kernels do not inline.
LIVE_STORES = {"virtio_queue_describe": "VirtioDesc_Live_store"}
RPI5_LIVE_STORES = {"xhci_dcbaa_store": "XhciDcbaa_Live_store"}


def live_write_steps(body):
    """The stores outside the frame, the cleans to memory and the barriers
    that a device outside the inner shareable domain sees, in order."""
    stores = set(shared_accesses(body, "st"))
    steps = []
    for i, text in enumerate(body):
        step = ("store" if i in stores else
                "clean" if text.startswith("dc cvac,") else
                "barrier" if text == "dsb sy" else None)
        if step and steps[-1:] != [step]:
            steps.append(step)
    return steps


def check_live_write_order(insns, stores):
    """An entry is visible before the index, and both before what follows."""
    failures = []
    for name, wanted in [(LIVE_KICK, LIVE_KICK_STEPS)] + [
            (name, LIVE_STORE_STEPS) for name in stores]:
        generated = stores.get(name)
        body = []
        for text in linked_function_body(insns, name).values():
            called = generated and re.fullmatch(rf"bl 0x[0-9a-f]+ <{generated}>", text)
            body += linked_function_body(insns, generated).values() if called else [text]
        if not body:
            failures.append(f"{name} is not in this image: the order of its writes to "
                            "a live DMA table is unverified (#2550)")
            continue
        steps = live_write_steps(body)
        if steps != wanted:
            failures.append(f"{name}: the device must see {', '.join(wanted)}, "
                            f"found {', '.join(steps) or 'nothing'} (#2550)")
    kick = list(linked_function_body(insns, LIVE_KICK).values())
    if kick and not any(AVAIL_IDX_STORE_RE.fullmatch(kick[i])
                        for i in shared_accesses(kick, "st")):
        failures.append(f"{LIVE_KICK}: the store must be avail.idx (#2047)")
    return failures


# GitHub issues #2484, #2492 and #2493: the kernel's `snapshot first`
# observations. The device writes the first field last. The compiler emits
# the order (test_takibi.ml, protocol-snapshots); here it is read in the
# linked kernel, after every later optimization.
FIRST_FIELD_SNAPSHOTS = {
    "VirtioUsed_virtio_used_peek": "0x2",   # VirtqUsedRing.idx
}
RPI5_FIRST_FIELD_SNAPSHOTS = {
    "XhciEvents_xhci_evt_poll": "0xc",      # Trb.dw3
    "GemRxRing_gem_rx_ring_peek": "0x0",    # GemDesc.addr_lo
    "GemTxRing_gem_tx_ring_peek": "0x4",    # GemDesc.ctrl
}
FIRST_FIELD_LOAD_RE = re.compile(r"ldrh? w\d+, \[x\d+(?:, #(0x[0-9a-f]+))?\]")
# The controller is behind PCIe, outside the inner shareable domain.
DEVICE_LOAD_BARRIER_RE = re.compile(r"(?:dsb|dmb) (?:sy|ld)")


def shared_accesses(body, kind):
    """The indices of the loads ("ld") or stores ("st") that do not touch the
    frame. A debug kernel also reaches its frame through a register set from
    sp."""
    frame, found = {"sp", "x29"}, []
    for i, text in enumerate(body):
        access = re.match(kind + r"\w+ .*\[(\w+)", text)
        if access and access[1] not in frame:
            found.append(i)
        target = re.match(r"(?!st|cmp|cb|tb)\w+ (x\d+), ?(\w*)", text)
        if target and target[1] != "x29":
            derived = re.fullmatch(r"(?:add|mov) x\d+, (\w+)(?:, #0x[0-9a-f]+)?", text)
            if derived and derived[1] in frame:
                frame.add(target[1])
            else:
                frame.discard(target[1])
    return found


def check_first_field_order(insns, snapshots):
    """The first field, a barrier, an invalidate, then the element."""
    failures = []
    for name, offset in snapshots.items():
        body = list(linked_function_body(insns, name).values())
        loads = shared_accesses(body, "ld")
        if not loads:
            failures.append(f"{name} loads nothing or is not in this image: its read "
                            "order (#2493) is unverified")
            continue
        first = FIRST_FIELD_LOAD_RE.fullmatch(body[loads[0]])
        if not first or (first[1] or "0x0") != offset:
            failures.append(f"{name}: the first load must be the field at {offset}, "
                            f"found `{body[loads[0]]}` (#2493)")
            continue
        between = body[loads[0]:loads[1]] if len(loads) > 1 else body[loads[0]:]
        barrier = next((i for i, text in enumerate(between)
                        if DEVICE_LOAD_BARRIER_RE.fullmatch(text)), None)
        if barrier is None or not any(text.startswith("dc ivac,") for text in between[barrier:]):
            failures.append(f"{name}: no barrier and invalidate between the first field "
                            "and the next load: the element may be older than the field (#2493)")
    return failures


# membarrier (GitHub issue #2375) counts on the ticks of the other CPUs. An
# exception entry is no barrier, and QEMU's TCG cannot show the reordering, so
# the two barriers are read here. The litmus tests MembarrierBefore and
# MembarrierAfter say what each one is for.
TICK_COUNT = "kernel_tick_note_core"


def check_tick_count_barriers(insns):
    """A full barrier, the count, a full barrier, and no other access."""
    steps = []
    for text in linked_function_body(insns, TICK_COUNT).values():
        # The debug kernel calls the barrier.
        step = ("barrier" if re.fullmatch(
                    r"d[ms]b ish|bl 0x[0-9a-f]+ <memory_barrier_full>", text) else
                "count" if re.match(r"(?:ld|st)(?:add|ax?r|l?xr)", text) else None)
        if step and steps[-1:] != [step]:
            steps.append(step)
    if steps != ["barrier", "count", "barrier"]:
        return [f"{TICK_COUNT}: a tick's count must stand between two full barriers "
                f"(#2375), found {', '.join(steps) or 'nothing'}"]
    return []


def linked_function_body(insns, name):
    return {pc: " ".join(text.split("//", 1)[0].split())
            for pc, text, fn in insns if fn == name}


def linked_calls(body, target):
    return [pc for pc, text in body.items()
            if re.fullmatch(rf"bl 0x[0-9a-f]+ <{target}>", text)]


def linked_transfer(text):
    opcode = text.split()[0]
    return (opcode.startswith("b.") or opcode in {
        "b", "bl", "br", "blr", "braa", "brab", "blraa", "blrab",
        "ret", "retaa", "retab", "cbz", "cbnz", "tbz", "tbnz",
    })


def linked_branch_targets(text):
    """Resolve an already decoded local branch; calls fall through."""
    if not linked_transfer(text) or text.startswith("bl ") or text == "ret":
        return ()
    target = re.search(r"0x([0-9a-f]+) <", text)
    if target is None or text.split()[0] in {"br", "blr", "braa", "brab", "blraa", "blrab", "retaa", "retab"}:
        raise ValueError("unsupported branch")
    return (int(target[1], 16),)


READER_DROP = "ext2_read_drop_should_wake"
READER_LEAVE = "ext2_read_leave"
READER_CALLERS = {"ext2_read_admit", READER_LEAVE}
WRITER_OBSERVATION = "ext2_mutation_in_flight"


def reader_drop_decrement(body):
    """Return the start and old-count comparison of the supported decrement."""
    for pc, text in body.items():
        compare = re.fullmatch(r"cmp (x\d+), #0x1", text)
        if compare is None:
            continue
        old = compare[1]
        lse = re.fullmatch(r"ldadd (x\d+), " + old + r", \[x\d+\]", body.get(pc - 4, ""))
        if lse and body.get(pc - 8) == f"mov {lse[1]}, #-0x1":
            return pc - 8, pc
        load = re.fullmatch(r"ldxr " + old + r", \[(x\d+)\]", body.get(pc - 16, ""))
        decrement = re.fullmatch(r"sub (x\d+), " + old + r", #0x1", body.get(pc - 12, ""))
        if load and decrement:
            store = re.fullmatch(
                rf"stxr (w\d+), {decrement[1]}, \[{load[1]}\]", body.get(pc - 8, ""))
            retry = re.fullmatch(r"cbnz (w\d+), 0x([0-9a-f]+) <[^>]+>", body.get(pc - 4, ""))
            if store and retry and store[1] == retry[1] and int(retry[2], 16) == pc - 16:
                return pc - 16, pc
    return None


def check_ext2_reader_drop(insns):
    """Check the reviewed out-of-line last-reader sequence in normal links."""
    prefix = "ext2 last-reader wake"
    body = linked_function_body(insns, READER_DROP)
    if not body:
        return [f"{prefix}: missing linked decrement helper"]
    entry = min(body)
    incoming = []
    for pc, text, name in insns:
        if name == READER_DROP or not re.search(r"<" + READER_DROP + r"(?:\+0x[0-9a-f]+)?>", text):
            continue
        instruction = " ".join(text.split("//", 1)[0].split())
        if linked_transfer(instruction):
            incoming.append((name, pc, instruction))
    if (len(incoming) != 2 or {name for name, _, _ in incoming} != READER_CALLERS
            or any(text != f"bl 0x{entry:x} <{READER_DROP}>" for _, _, text in incoming)):
        return [f"{prefix}: expected two direct helper calls from admit and leave, found {incoming}"]
    leave = linked_function_body(insns, READER_LEAVE)
    leave_call = next(pc for name, pc, _ in incoming if name == READER_LEAVE)
    if (leave.get(leave_call - 4) != "dsb ish"
            or any(linked_transfer(text) for pc, text in leave.items() if pc < leave_call)):
        return [f"{prefix}: admitted release lacks a straight-line barrier before the drop"]
    query = linked_calls(body, WRITER_OBSERVATION)
    decrement = reader_drop_decrement(body)
    if len(query) != 1 or decrement is None:
        return [f"{prefix}: missing committed decrement/old-count comparison or writer observation"]
    start, compare = decrement
    decision = compare + 4
    if not re.fullmatch(r"b\.eq 0x[0-9a-f]+ <[^>]+>", body.get(decision, "")):
        return [f"{prefix}: old-count comparison must select the last-reader edge"]
    last, = linked_branch_targets(body[decision])

    # The LSE and exclusive-retry shapes have one successful fallthrough
    # through the comparison. Reject any other entry into that sequence.
    pending = [(entry, "before")]
    visited = set()
    observed = False
    while pending:
        pc, state = pending.pop()
        if (pc, state) in visited:
            continue
        visited.add((pc, state))
        text = body.get(pc)
        if text is None:
            return [f"{prefix}: branch leaves the reviewed helper"]
        if pc == query[0]:
            if state != "barrier":
                return [f"{prefix}: writer observation lacks DSB ISH after the committed decrement"]
            state = "observed"
            observed = True
        if text == "ret":
            if state in {"before", "last", "barrier"}:
                return [f"{prefix}: return bypasses decrement or last-reader writer observation"]
            continue
        if text.startswith("bl ") and pc != query[0]:
            return [f"{prefix}: unexpected call before return: {text}"]
        try:
            targets = linked_branch_targets(text)
        except ValueError:
            return [f"{prefix}: unsupported transfer: {text}"]
        for target in targets:
            if start < target <= decision:
                return [f"{prefix}: branch bypasses the start of the decrement sequence"]
            if target <= pc and (pc, target) != (compare - 4, start):
                return [f"{prefix}: unexpected cycle in reader drop"]
        if pc == decision:
            pending.extend(((last, "last"), (pc + 4, "not-last")))
            continue
        if not text.startswith("b "):
            targets += (pc + 4,)
        if state == "last" and text == "dsb ish":
            state = "barrier"
        pending.extend((target, state) for target in targets)
    if not observed:
        return [f"{prefix}: writer observation is unreachable"]
    return []


def check_identity_table_publication(insns):
    """Require the linked boot identity constructor to complete its stores."""
    name = "mmu_init_kernel_identity_tables"
    body = linked_function_body(insns, name)
    writers = set(linked_calls(body, "mmu_table_entry_write"))
    fills = set(linked_calls(body, "mmu_init_identity_l3"))
    if not (writers and fills):
        return ["identity table publication: missing descriptor writer or L3 fill"]

    pending = [(min(body), False)]
    visited = set()
    returned = False
    while pending:
        pc, complete = pending.pop()
        if (pc, complete) in visited:
            continue
        visited.add((pc, complete))
        text = body.get(pc)
        if text is None:
            return ["identity table publication: control leaves the constructor"]
        if text == "ret":
            if not complete:
                return ["identity table publication: return before a post-write dsb ishst"]
            returned = True
            continue
        if pc in writers or pc in fills:
            complete = False
        elif text == "dsb ishst":
            complete = True
        elif text.startswith("bl "):
            return ["identity table publication: unexpected direct call"]
        try:
            targets = linked_branch_targets(text)
        except ValueError:
            return ["identity table publication: unsupported branch"]
        if not text.startswith("b "):
            targets += (pc + 4,)
        pending.extend((dest, complete) for dest in targets)

    if not returned or not (writers | fills) <= {pc for pc, _ in visited}:
        return ["identity table publication: unreachable writer, fill or return"]
    return []


def check_crash_snapshot_output(insns):
    """Check the handwritten leaf's 32-byte output through incoming x1."""
    name = "crash_snapshot_copy_saved_frame"
    body = linked_function_body(insns, name)
    if not body:
        return [f"crash snapshot output: missing {name}"]
    code = list(body.values())
    if (len(code) != 9 or code[-1] != "ret"
            or list(body) != list(range(min(body), min(body) + 9 * 4, 4))):
        return ["crash snapshot output: expected four load/store pairs and one return"]
    for pair, offset in enumerate((0, 8, 16, 24)):
        load, store = code[2 * pair:2 * pair + 2]
        source = re.fullmatch(r"ldr (x(?:[2-9]|1[0-7])), \[x0(?:, #0x[0-9a-f]+)?\]", load)
        address = "[x1]" if offset == 0 else f"[x1, #0x{offset:x}]"
        if source is None or store != f"str {source[1]}, {address}":
            return [f"crash snapshot output: expected a 64-bit store at x1 + {offset}"]
    return []


def check_l3_linked_order(body, before, after, reset):
    """Check that each reachable protected edge passes its boundary first."""
    pending = [(min(body), False)]
    seen = set()
    reached = set()
    terminal = set(linked_calls(body, "kernel_invariant_stop_asm"))
    while pending:
        pc, ready = pending.pop()
        if (pc, ready) in seen:
            continue
        seen.add((pc, ready))
        text = body.get(pc)
        if text is None:
            return False
        if pc in after:
            if not ready:
                return False
            reached.add(pc)
        if text == "ret" or pc in terminal:
            continue
        try:
            targets = linked_branch_targets(text)
        except ValueError:
            return False
        if not text.startswith("b "):
            targets += (pc + 4,)
        pending.extend((dest, pc in before or ready and pc not in reset)
                       for dest in targets)
    reachable = {pc for pc, _ in seen}
    return reached == after and before <= reachable


def linked_walk_step(insns, body, target, step):
    """The calls of `body` that reach `target`: its own, or those of the step
    that the walks of a root's user tables share (#2738), which a debug build
    keeps as a call. Such a step counts only when it is straight-line code that
    calls `target` once, so that calling it is calling `target`."""
    direct = set(linked_calls(body, target))
    through = set(linked_calls(body, step))
    if not through:
        return direct
    inner = linked_function_body(insns, step)
    branches = any(linked_transfer(text) and text != "ret"
                   and not text.startswith("bl ") for text in inner.values())
    if direct or branches or len(linked_calls(inner, target)) != 1:
        return set()
    return through


def check_owned_user_l3_retirement(insns, release):
    """Check the scoped batch, architecture guard and physical owner return."""
    complete_name = "address_space_leaf_table_complete_batch"
    flush_name = "address_space_leaf_table_flush_batch"
    return_name = "address_space_leaf_table_return_detached"
    complete = linked_function_body(insns, complete_name)
    flush = linked_function_body(insns, flush_name)
    owner_return = linked_function_body(insns, return_name)
    lookup = linked_walk_step(insns, release, "mmu_user_leaf_physical",
                              "address_space_walk_branch")
    unlink = linked_walk_step(insns, release, "mmu_user_leaf_remove",
                              "address_space_walk_unlink")
    detached = set(linked_calls(release, "address_space_leaf_table_mark_detached"))
    completed = set(linked_calls(release, complete_name))
    if not (lookup and unlink and detached and completed):
        return ["user L3 retirement: missing lookup, unlink, detach or batch completion"]
    if any(linked_calls(release, target) for target in
           ("page_transferred_release_physical", "page_free", return_name, flush_name)):
        return ["user L3 retirement: bulk return can bypass scoped completion"]
    if not check_l3_linked_order(release, unlink, detached, lookup):
        return ["user L3 retirement: detach bypasses L2 unlink"]
    for site in detached:
        for pc in range(site + 4, site + 64, 4):
            text = release.get(pc, "ret")
            if re.fullmatch(r"stp x0, x1, \[x\d+(?:, #0x[0-9a-f]+)?\]", text):
                break
            if linked_transfer(text) or re.match(r"\w+ [xw][01],", text):
                return ["user L3 retirement: missing detached handle pair store"]
        else:
            return ["user L3 retirement: missing detached handle pair store"]

    flushes = set(linked_calls(complete, flush_name))
    returns = set(linked_calls(complete, return_name))
    if not (len(flushes) == len(returns) == 1 and
            check_l3_linked_order(complete, flushes, returns, set())):
        return ["user L3 retirement: table return bypasses the scoped flush"]
    if not close_slot_registers(complete, min(complete), (0,),
                                {pc: 0 for pc in flushes | returns}):
        return ["user L3 retirement: flush and return use different batch storage"]
    if len(linked_calls(owner_return, "page_free")) != 1 or linked_calls(
            owner_return, "page_transferred_release_physical"):
        return ["user L3 retirement: detached record must return its owner"]

    read = linked_calls(flush, "address_space_asid")
    invalidate = linked_calls(flush, "mmu_tlb_invalidate_asid")
    if len(read) != 1 or len(invalidate) != 1:
        return ["user L3 retirement: missing scoped ASID read or invalidate"]
    test = read[0] + 4
    # DWARF records the observed ASID in a stack slot without changing x0.
    if SPILL_X0.fullmatch(flush.get(test, "")):
        test += 4
    test_text = flush.get(test, "")
    try:
        branches = linked_branch_targets(test_text) if test_text else ()
    except ValueError:
        branches = ()
    if (not test_text.startswith("cbz x0, ") or branches != (invalidate[0] + 4,)
            or test + 4 != invalidate[0]
            or not check_l3_linked_order(flush, set(read), set(invalidate), set())):
        return ["user L3 retirement: unexpected scoped ASID zero guard"]
    return []


def check_user_l3_retirement(insns):
    """Check the linked ASID gate before bulk L3 table returns."""
    invalidate = "mmu_tlb_invalidate_asid"
    unlink = linked_function_body(insns, "mmu_user_leaf_remove")
    writer = set(linked_calls(unlink, "mmu_table_entry_write"))
    flush = linked_function_body(insns, invalidate)
    for name, code, effects in (
            ("unlink", unlink, [*writer, "dsb ishst", "ret"]),
            ("invalidate", flush, ["tlbi aside1is", "dsb ish", "isb", "ret"])):
        # llvm-objdump can attribute the final zero alignment word to the leaf.
        tail = list(code.items())[-2:]
        if len(tail) == 2 and [text for _, text in tail] == ["ret", "udf #0x0"]:
            del code[tail[1][0]]
        actual = [pc if pc in writer and name == "unlink"
                  else "tlbi aside1is" if text.startswith("tlbi aside1is, ")
                  else text for pc, text in code.items()
                  if linked_transfer(text) or text.startswith(("tlbi ", "dsb ", "isb"))]
        if (actual != effects or not code or list(code.values())[-1] != "ret"
                or name == "unlink" and len(writer) != 1):
            return [f"user L3 retirement: unexpected {name} emission"]

    body = linked_function_body(insns, "address_space_release_user_mappings")
    if linked_function_body(insns, "address_space_leaf_table_complete_batch"):
        return check_owned_user_l3_retirement(insns, body)
    lookups = set(linked_calls(body, "mmu_user_leaf_physical"))
    backing = set(linked_calls(body, "address_space_backing_read"))
    returns = set(linked_calls(body, "page_transferred_release_physical"))
    flushes = set(linked_calls(body, invalidate))
    unlinks = set(linked_calls(body, "mmu_user_leaf_remove"))
    if not (lookups and unlinks and returns and flushes):
        return ["user L3 retirement: missing lookup, unlink, invalidate or table return"]

    # The backing snapshot returns its ASID in x3. Debug may spill it once.
    # Accept a flush only with both paths of the observed ASID check.
    guarded = {}
    previous = {}
    for pc in flushes:
        test = pc - 8
        read = test - 4
        if re.fullmatch(r"str x3, \[sp(?:, #0x[0-9a-f]+)?\]", body.get(read, "")):
            previous[read] = read - 4
            read -= 4
        try:
            zero = linked_branch_targets(body.get(test, "nop"))
        except ValueError:
            zero = ()
        if (read not in backing or body.get(pc - 4) != "mov x0, x3"
                or not body.get(test, "").startswith("cbz x3, ")
                or zero != (pc + 4,)):
            return ["user L3 retirement: unsupported ASID guard"]
        previous.update({test: test - 4, pc - 4: test, pc: pc - 4})
        guarded[test] = pc + 4

    # The lookup starts a branch iteration, so a completed gate from an
    # earlier batch cannot authorize a new batch. Returns within one batch
    # leave its completed gate available for the rest of that return loop.
    pending = [(min(body), False)]
    visited = set()
    reached_returns = set()
    while pending:
        pc, gated = pending.pop()
        if (pc, gated) in visited:
            continue
        visited.add((pc, gated))
        text = body.get(pc)
        if text is None:
            return ["user L3 retirement: control leaves bulk retirement"]
        if pc in returns:
            if not gated:
                return ["user L3 retirement: table return bypasses the ASID guard"]
            reached_returns.add(pc)
        if text == "ret":
            continue
        try:
            targets = linked_branch_targets(text)
        except ValueError:
            return ["user L3 retirement: unsupported branch in bulk retirement"]
        if not text.startswith("b "):
            targets += (pc + 4,)
        for dest in targets:
            if dest in previous and previous[dest] != pc:
                return ["user L3 retirement: branch enters the ASID guard"]
            crossed_guard = pc in flushes or guarded.get(pc) == dest
            next_gated = crossed_guard or (gated and pc not in lookups)
            pending.append((dest, next_gated))
    reachable = {pc for pc, _ in visited}
    if not (lookups | unlinks | flushes) <= reachable:
        return ["user L3 retirement: unreachable lookup, unlink or invalidate"]
    if reached_returns != returns:
        return ["user L3 retirement: unreachable table return"]
    return []


def close_slot_registers(body, entry, sources, expected, stack_slot=None):
    """Follow one known address through register moves and direct call edges."""
    pending = [(entry, frozenset(sources), stack_slot is not None)]
    seen = set()
    reached = set()
    while pending:
        pc, registers, frame_live = pending.pop()
        if (pc, registers, frame_live) in seen:
            continue
        seen.add((pc, registers, frame_live))
        if pc not in body:
            return False
        text = body[pc]
        opcode, _, operands = text.partition(" ")
        if stack_slot is not None and pc == stack_slot[1]:
            registers, frame_live = frozenset(), False
        if pc in expected:
            if expected[pc] not in registers:
                return False
            reached.add(pc)
        if opcode == "ret":
            continue
        if opcode in {"br", "blr", "braa", "brab", "blraa", "blrab"}:
            return False
        if opcode == "bl":
            if any(operands.endswith(f"<{stop}>") for stop in STOP_ENTRIES):
                continue
            registers = frozenset(r for r in registers if 19 <= r <= 29)
        elif opcode == "b" or opcode.startswith("b.") or opcode in {"cbz", "cbnz", "tbz", "tbnz"}:
            target = re.search(r"0x([0-9a-f]+) <", operands)
            if target is None:
                return False
            pending.append((int(target[1], 16), registers, frame_live))
            if opcode == "b":
                continue
        elif opcode not in {"cmp", "cmn", "tst", "nop"} and not opcode.startswith("st"):
            written = re.match(r"[wx](\d+)(?:, [wx](\d+))?", operands)
            if written:
                dest = int(written[1])
                move = re.fullmatch(r"mov x\d+, x(\d+)", text)
                keep = (move is not None and int(move[1]) in registers
                        or frame_live and (
                            re.fullmatch(rf"add x\d+, sp, #0x{stack_slot[0]:x}", text)
                            or stack_slot[0] == 0 and re.fullmatch(r"mov x\d+, sp", text)))
                killed = {dest}
                if opcode in {"ldp", "ldnp"} and written[2]:
                    killed.add(int(written[2]))
                registers = (registers - killed) | ({dest} if keep else set())
        pending.append((pc + 4, registers, frame_live))
    return reached == expected.keys()


def check_close_slot_out_of_line(insns, caller, finalizer_call):
    reservation = linked_calls(caller, "kernel_process_close_slot_reserve")
    finalizer = linked_function_body(insns, CLOSE_SLOT_FINALIZER)
    if len(reservation) != 1 or not finalizer:
        return ["close continuation: missing out-of-line reservation or finalizer"]
    # Debug builds save registers first, then allocate a fixed local area.
    local = [(pc, re.fullmatch(r"sub sp, sp, #(0x[0-9a-f]+)", text))
             for pc, text in caller.items() if text.startswith("sub sp,")]
    slot = [re.fullmatch(r"add x1, sp, #(0x[0-9a-f]+)", caller.get(pc, ""))
            for pc in range(reservation[0] - 12, reservation[0], 4)]
    slot = [match for match in slot if match]
    if len(local) != 1 or not local[0][1] or len(slot) != 1:
        return ["close continuation: missing debug local frame or reserved slot"]
    frame_size = int(local[0][1][1], 16)
    changes = [(pc, text) for pc, text in caller.items()
               if re.match(r"\w+ sp,", text)
               or re.search(r"\[sp(?:, [^]]+)?\](?:!|,)", text)]
    texts = [text for _, text in changes]
    # Two prologue shapes. The pre-indexed save then a local sub; or, for a
    # smaller frame (#1571), one allocation with the saved registers at its
    # top -- sub sp, #F; stp x29, x30, [sp, #L] ... ldp x29, x30, [sp, #L];
    # add sp, #F -- whose local area is [0, L) with at most 0x60 of saves.
    # Either way the release is that shape's own matched add.
    saves = [re.fullmatch(r"stp x29, x30, \[sp, #(0x[0-9a-f]+)\]", text)
             for text in caller.values()]
    saves = [match for match in saves if match]
    if (len(changes) == 2 and len(saves) == 1
            and texts[0] == f"sub sp, sp, #0x{frame_size:x}"
            and texts[1] == f"add sp, sp, #0x{frame_size:x}"
            and 0 < frame_size - int(saves[0][1], 16) <= 0x60):
        local_end = int(saves[0][1], 16)
        release = changes[1][0]
        restores = [pc for pc, text in caller.items()
                    if text == f"ldp x29, x30, [sp, #0x{local_end:x}]"]
        if len(restores) != 1 or not changes[0][0] < restores[0] < release:
            return ["close continuation: debug caller must keep one fixed local area"]
        frame_size = local_end
    elif (len(changes) != 4
            or not re.fullmatch(r"stp x29, x30, \[sp, #-0x60\]!", texts[0])
            or texts[1] != f"sub sp, sp, #0x{frame_size:x}"
            or texts[2] != f"add sp, sp, #0x{frame_size:x}"
            or not re.fullmatch(r"ldp x29, x30, \[sp\], #0x60", texts[3])):
        return ["close continuation: debug caller must keep one fixed local area"]
    else:
        release = changes[2][0]
    offset = int(slot[0][1], 16)
    if offset % 16 or offset + 192 > frame_size:
        return ["close continuation: debug slot exceeds its aligned local frame"]
    if not close_slot_registers(caller, local[0][0] + 4, (),
                                {reservation[0]: 1, finalizer_call: 2}, (offset, release)):
        return ["close continuation: debug finalizer did not receive the reserved slot"]
    parks = {}
    for target, register in CLOSE_SLOT_ARGUMENTS.items():
        if target == "kernel_process_close_slot_reserve":
            continue
        calls = linked_calls(finalizer, target)
        if len(calls) != 1:
            return [f"close continuation: expected one debug finalizer call to {target}"]
        parks[calls[0]] = register
    if not close_slot_registers(finalizer, min(finalizer), (2,), parks):
        return ["close continuation: debug finalizer did not preserve the slot into both parks"]
    return []


def check_close_slot_arguments(insns):
    """Compare the stack slot passed in the three straight-line ABI setups."""
    if not any(fn == CLOSE_SAVE for _, _, fn in insns):
        return []
    caller = linked_function_body(insns, CLOSE_SLOT_CALLER)
    finalizers = linked_calls(caller, CLOSE_SLOT_FINALIZER)
    if finalizers:
        if len(finalizers) != 1:
            return ["close continuation: expected one out-of-line finalizer"]
        return check_close_slot_out_of_line(insns, caller, finalizers[0])
    body = list(caller.values())
    stack_changes = [text for text in body
                     if re.match(r"\w+ sp,", text)
                     or re.search(r"\[sp(?:, [^]]+)?\](?:!|,)", text)]
    if len(stack_changes) != 2:
        return ["close continuation: expected one fixed stack frame"]
    allocate = re.fullmatch(r"sub sp, sp, #(0x[0-9a-f]+)", stack_changes[0])
    release = re.fullmatch(r"add sp, sp, #(0x[0-9a-f]+)", stack_changes[1])
    if not allocate or not release or allocate[1] != release[1]:
        return ["close continuation: stack frame changes between calls"]
    frame_bytes = int(allocate[1], 16)

    offsets = []
    for target, pointer in CLOSE_SLOT_ARGUMENTS.items():
        calls = [i for i, text in enumerate(body)
                 if re.fullmatch(rf"bl 0x[0-9a-f]+ <{target}>", text)]
        if len(calls) != 1:
            return [f"close continuation: expected one caller setup for {target}"]
        index = calls[0]
        setup = body[max(index - 4, 0):index]
        address = [re.fullmatch(rf"add x{pointer}, sp, #(0x[0-9a-f]+)", text)
                   for text in setup if re.match(rf"\w+ [wx]{pointer},", text)]
        if len(address) != 1 or not address[0]:
            return [f"close continuation: {target} must receive its stack slot by address"]
        offsets.append(int(address[0][1], 16))

    offset = offsets[0]
    if any(candidate != offset for candidate in offsets) or offset % 16 or offset + 192 > frame_bytes:
        return ["close continuation: reservation and both park paths need the same aligned slot"]
    return []


SELECTED_CLOSE_SLOT_CHAIN = (
    ("kernel_signal_return_deliver_selected", "signal_return_exit_reserved", 1),
    ("signal_return_exit_reserved", "kernel_syscall_clone_files_reap_reserved", 1),
    ("kernel_syscall_clone_files_reap_reserved", "tcp_connection_take_parked_reserved", 2),
    ("tcp_connection_take_parked_reserved", "kernel_process_task_mutex_park_reserved", 0),
    ("kernel_process_task_mutex_park_reserved", CLOSE_PARK, 0),
)


def selected_close_slot_chain(insns):
    """The chain with the departure route of this image: the slot is the second
    argument of each of its calls."""
    route = close_departure_route(insns)
    return SELECTED_CLOSE_SLOT_CHAIN + tuple(
        (caller, target, 1) for caller, target in zip(route, route[1:]))


def check_selected_close_slot(insns, takibi_object):
    """Bind the certified local close slot to the actual selected save leaf."""
    from buildcheck_frame_size import frames
    from check_slot_pool_entries import SELECTED_HOOK, SELECTED_RESTORE

    if not any(fn == SELECTED_RESTORE for _, _, fn in insns):
        return []
    if takibi_object is None:
        return ["selected close continuation: missing object frame sizes"]
    try:
        sizes = frames(Path(takibi_object).read_bytes())
        chain = selected_close_slot_chain(insns)
        depth = sizes[SELECTED_HOOK] + sum(sizes[caller] for caller, _, _ in chain)
    except (OSError, ValueError, KeyError) as error:
        return [f"selected close continuation: cannot bind fixed stack frames: {error}"]
    if depth > 15552:
        return ["selected close continuation: direct save chain exceeds canonical frame headroom"]

    incoming_register = None
    for caller, target, outgoing_register in chain:
        body = linked_function_body(insns, caller)
        calls = linked_calls(body, target)
        if len(calls) != 1:
            return [f"selected close continuation: expected one direct {caller} to {target} call"]
        call, = calls
        if incoming_register is None:
            placement = selected_slot_placement(body, call, outgoing_register)
            if placement is None:
                return ["selected close continuation: slot must fit in a fixed aligned local frame"]
            entry, offset, released = placement
            valid = close_slot_registers(
                body, entry, (), {call: outgoing_register}, (offset, released))
        else:
            valid = close_slot_registers(body, min(body), (incoming_register,), {call: outgoing_register})
        if not valid:
            return [f"selected close continuation: {caller} does not pass the same slot to {target}"]
        incoming_register = outgoing_register
    return []


def selected_slot_placement(body, call, register):
    local = [(pc, size) for pc, text in body.items()
             if (size := re.fullmatch(r"sub sp, sp, #(0x[0-9a-f]+)", text))]
    if len(local) != 1:
        return None
    allocation, size = local[0]
    releases = [pc for pc, text in body.items() if text == f"add sp, sp, #{size[1]}"]
    if len(releases) != 1 or not allocation < call < releases[0]:
        return None
    release, = releases
    if any(re.match(r"\w+ sp,", text) or re.search(r"\[sp(?:, [^]]+)?\](?:!|,)", text)
           for pc, text in body.items() if allocation < pc < release):
        return None

    offsets = []
    for pc in range(max(allocation + 4, call - 24), call, 4):
        text = body.get(pc, "")
        if text == f"mov x{register}, sp":
            offsets.append(0)
        elif address := re.fullmatch(rf"add x{register}, sp, #(0x[0-9a-f]+)", text):
            offsets.append(int(address[1], 16))
    if len(offsets) != 1:
        return None
    offset, = offsets
    if offset % 16 or offset + 192 > int(size[1], 16):
        return None
    return allocation + 4, offset, release


def selected_close_slot_controls():
    body = {
        0: "sub sp, sp, #0xf0",
        4: "mov x3, sp",
        8: "bl 0x100 <signal_return_exit_reserved>",
        12: "add sp, sp, #0xf0",
        16: "ret",
    }
    if (selected_slot_placement(body, 8, 3) != (4, 0, 12)
            or not close_slot_registers(body, 4, (), {8: 3}, (0, 12))):
        return ["selected close continuation control: aligned local slot refused"]
    for replacement in ("mov x3, x0", "add x3, sp, #0x8", "add x3, sp, #0x40"):
        if selected_slot_placement({**body, 4: replacement}, 8, 3) is not None:
            return [f"selected close continuation control: accepted {replacement}"]
    if close_slot_registers({**body, 4: "mov x3, x9"}, 4, (), {8: 3}, (0, 12)):
        return ["selected close continuation control: substituted address reached the save chain"]
    return []


def check_close_slot_layout(insns, takibi_object):
    if not any(fn == CLOSE_SAVE for _, _, fn in insns):
        return []
    if takibi_object is None:
        return ["close continuation: compiler struct layout facts are required"]
    from struct_layout_gdb import read_structs
    try:
        layouts = read_structs(takibi_object + ".facts/structs.tsv")
    except OSError as error:
        return [f"close continuation: cannot read struct layout facts: {error}"]
    layout = layouts.get("CloseContinuationStorage", [])
    if dict(layout) != {"words": "0", ".size": "192", ".members": "1"} or len(layout) != 3:
        return ["close continuation: storage needs one 192-byte field at offset zero"]
    return []


def check_close_slot_order(insns):
    """Require successful reservation before teardown, and teardown before park."""
    if not any(fn == CLOSE_SAVE for _, _, fn in insns):
        return []
    body = {pc: " ".join(text.split("//", 1)[0].split())
            for pc, text, fn in insns if fn == CLOSE_SLOT_CALLER}
    if not body:
        return ["close continuation: missing close caller"]

    def call_site(target):
        return [pc for pc, text in body.items()
                if re.fullmatch(rf"bl 0x[0-9a-f]+ <{target}>", text)]

    reservation = call_site("kernel_process_close_slot_reserve")
    detach = call_site("unified_fd_close_in")
    parks = (call_site("trial_process_close_park_busy")
             + call_site("trial_process_close_park_readers"))
    finalizers = call_site(CLOSE_SLOT_FINALIZER)
    if not parks and len(finalizers) == 1:
        parks = finalizers
    elif finalizers or len(parks) != 2:
        return ["close continuation: missing or duplicate retirement route"]
    if len(reservation) != 1 or len(detach) != 1:
        return ["close continuation: missing or duplicate reservation, detach or park"]
    decision = reservation[0] + 8
    if (body.get(decision - 4) != "cmp w0, #0x1"
            or not body.get(decision, "").startswith("b.ne ")):
        return ["close continuation: reservation success must take the fallthrough"]

    pending = [(min(body), False, False)]
    visited = set()
    while pending:
        pc, reserved, detached = pending.pop()
        state = pc, reserved, detached
        if state in visited:
            continue
        visited.add(state)
        if pc not in body:
            return ["close continuation: branch leaves the close caller"]
        if pc == detach[0]:
            if not reserved:
                return ["close continuation: FD removal reachable before successful reservation"]
            detached = True
        if pc in parks and not (reserved and detached):
            return ["close continuation: park reachable before reserved FD removal"]

        text = body[pc]
        opcode = text.split()[0]
        if opcode == "ret":
            continue
        try:
            targets = linked_branch_targets(text)
        except ValueError:
            return ["close continuation: unrecognized or indirect branch in close caller"]
        for destination in targets:
            if destination in {decision - 4, decision}:
                return ["close continuation: branch bypasses the reservation call or comparison"]
            pending.append((destination, reserved, detached))
        if opcode != "b":
            pending.append((pc + 4, reserved or pc == decision, detached))
    reached = {pc for pc, _, _ in visited}
    if not set(detach + parks).issubset(reached):
        return ["close continuation: caller lacks reachable FD removal or park"]
    return []


def close_slot_order_controls():
    code = [
        "cbz w1, 0x24 <close+0x24>",
        "bl 0x100 <kernel_process_close_slot_reserve>",
        "cmp w0, #0x1",
        "b.ne 0x24 <close+0x24>",
        "bl 0x200 <unified_fd_close_in>",
        "cbz w1, 0x20 <close+0x20>",
        "bl 0x300 <trial_process_close_park_busy>",
        "b 0x24 <close+0x24>",
        "bl 0x400 <trial_process_close_park_readers>",
        "ret",
    ]
    complete = [(i * 4, text, CLOSE_SLOT_CALLER) for i, text in enumerate(code)]
    complete.append((0x500, "msr DAIFSet, #0x2", CLOSE_SAVE))
    if check_close_slot_order(complete):
        return ["close continuation control: valid reservation order rejected"]
    failures = []
    for pc, replacement, diagnostic in (
            (0, "cbz w1, 0x10 <close+0x10>", "FD removal reachable"),
            (12, "b.ne 0x10 <close+0x10>", "FD removal reachable"),
            (0, "cbz w1, 0x20 <close+0x20>", "park reachable"),
            (0, "cbz w1, 0x0c <close+0x0c>", "bypasses the reservation")):
        altered = [(address, replacement if address == pc else text, fn)
                   for address, text, fn in complete]
        if not any(diagnostic in problem for problem in check_close_slot_order(altered)):
            failures.append(f"close continuation control: accepted {replacement}")
    return failures


def close_slot_argument_controls():
    caller = CLOSE_SLOT_CALLER
    code = [
        "sub sp, sp, #0x1e0",
        "add x1, sp, #0xb0",
        "nop",
        "bl 0x100 <kernel_process_close_slot_reserve>",
        "nop",
        "nop",
        "nop",
        "add x0, sp, #0xb0",
        "nop",
        "mov x2, x20",
        "bl 0x200 <trial_process_close_park_busy>",
        "nop",
        "nop",
        "nop",
        "add x1, sp, #0xb0",
        "nop",
        "bl 0x300 <trial_process_close_park_readers>",
        "add sp, sp, #0x1e0",
    ]
    complete = [(i * 4, text, caller) for i, text in enumerate(code)]
    complete.append((0x400, "msr DAIFSet, #0x2", CLOSE_SAVE))
    if check_close_slot_arguments(complete):
        return ["close continuation control: valid stack slot setups rejected"]
    failures = []
    for pc, replacement, diagnostic in (
            (28, "add x0, sp, #0xa0", "same aligned slot"),
            (28, "mov x0, x19", "stack slot by address"),
            (36, "sub sp, sp, #0x10", "fixed stack frame")):
        altered = [(address, replacement if address == pc else text, fn)
                   for address, text, fn in complete]
        if not any(diagnostic in failure for failure in check_close_slot_arguments(altered)):
            failures.append(f"close continuation control: accepted {replacement}")
    # Debug builds pass the same stack address through the finalizer.
    debug = [
        "stp x29, x30, [sp, #-0x60]!",
        "sub sp, sp, #0x1b0",
        "add x1, sp, #0xd0",
        "bl 0x100 <kernel_process_close_slot_reserve>",
        "cmp w0, #0x1",
        "b.ne 0x28 <close+0x28>",
        "bl 0x200 <unified_fd_close_in>",
        "add x2, sp, #0xd0",
        "bl 0x300 <syscall_finish_inode_retirement>",
        "nop",
        "add sp, sp, #0x1b0",
        "ldp x29, x30, [sp], #0x60",
        "ret",
    ]
    finalizer = [
        "mov x20, x2",
        "bl 0x400 <syscall_close_retirement_drain>",
        "mov x0, x20",
        "bl 0x500 <trial_process_close_park_busy>",
        "mov x1, x20",
        "bl 0x600 <trial_process_close_park_readers>",
        "ret",
    ]
    complete = ([(i * 4, text, caller) for i, text in enumerate(debug)]
                + [(0x300 + i * 4, text, CLOSE_SLOT_FINALIZER)
                   for i, text in enumerate(finalizer)]
                + [(0x800, "msr DAIFSet, #0x2", CLOSE_SAVE)])
    if check_close_slot_arguments(complete) or check_close_slot_order(complete):
        failures.append("close continuation control: valid debug retirement rejected")
    for pc, replacement, check in (
            (28, "add x2, sp, #0xc0", check_close_slot_arguments),
            (28, "sub sp, sp, #0x10", check_close_slot_arguments),
            (0x308, "mov x0, x19", check_close_slot_arguments),
            (0x310, "mov x1, x19", check_close_slot_arguments),
            (20, "b.ne 0x20 <close+0x20>", check_close_slot_order)):
        altered = [(address, replacement if address == pc else text, fn)
                   for address, text, fn in complete]
        if not check(altered):
            failures.append(f"close continuation control: accepted debug {replacement}")
    return failures


# GitHub issue #1551: arch-neutral kernel code names the DAIF.I mask and the
# priority-mask reset through cpu.tkb's `inline` wrappers. An optimized image
# inlines them; the debug image (no inliner) calls them. A call to one counts
# as its body: the wrapper's own instructions, frame setup and `ret` dropped,
# stand where the call was, so the checks below judge what actually runs.
ARCH_INLINE_WRAPPERS = ("irq_cpu_mask", "irq_mask_reset_user")
_WRAPPER_FRAME = re.compile(
    r"^(?:ret\b|stp\s+x29,\s*x30,|ldp\s+x29,\s*x30,|mov\s+x29,\s*sp$)", re.I)


def expand_arch_wrappers(insns):
    bodies = {}
    for address, text, fn in insns:
        if fn in ARCH_INLINE_WRAPPERS and not _WRAPPER_FRAME.match(text):
            bodies.setdefault(fn, []).append(text)
    if not bodies:
        return insns
    call = re.compile(r"^bl\s+.*<(%s)>$" % "|".join(ARCH_INLINE_WRAPPERS))
    expanded = []
    for address, text, fn in insns:
        match = call.match(text)
        if match and match.group(1) in bodies:
            expanded.extend((address, item, fn) for item in bodies[match.group(1)])
        else:
            expanded.append((address, text, fn))
    return expanded


def call_graph(insns):
    """Direct `bl` edges between the image's functions."""
    edges = {}
    target = re.compile(r"^bl\s+0x[0-9a-f]+\s+<([\w.$]+)>$", re.I)
    for _, text, fn in insns:
        match = target.match(text)
        if match:
            edges.setdefault(fn, set()).add(match.group(1))
    return edges


def check_retransmit_pass_placement(insns):
    """#846: only the interrupt return reaches the retransmit pass."""
    failures = []
    wrapper = [text for _, text, fn in insns if fn == IRQ_RETURN_HOOK]
    calls = [text for text in wrapper if re.match(r"^bl\s", text)]
    hook_call = re.compile(r"^bl\s+.*<%s>$" % STACK_SWITCH_HOOK)
    pass_call = re.compile(r"^bl\s+.*<%s>$" % RETRANSMIT_PASS)
    if (not calls or not hook_call.match(calls[0]) or
            not any(pass_call.match(text) for text in calls[1:])):
        failures.append(
            "issue #846 regression: %s must call %s first, with the frame "
            "address it was given, and then %s" %
            (IRQ_RETURN_HOOK, STACK_SWITCH_HOOK, RETRANSMIT_PASS))
    elif any(re.match(r"^(?:mov|ldr|add|sub)\s+x0,", text)
             for text in wrapper[:wrapper.index(calls[0])]):
        failures.append(
            "issue #846 regression: %s changes x0 before it calls %s" %
            (IRQ_RETURN_HOOK, STACK_SWITCH_HOOK))
    else:
        # The pass runs unmasked, so DAIF.I must be set again after the last
        # call to it and before every return: the generated restore that
        # follows the hook relies on it (maintainer, 2026-10-24).
        mask = re.compile(r"^msr\s+DAIFSet,\s*#0x[2-9a-f]$", re.I)
        unmask = re.compile(r"^msr\s+DAIFClr,\s*#0x[2-9a-f]$", re.I)
        last_pass = max(index for index, text in enumerate(wrapper)
                        if pass_call.match(text))
        for index, text in enumerate(wrapper):
            if not re.match(r"^ret\b", text) or index < last_pass:
                continue
            between = wrapper[last_pass + 1:index]
            masked = [i for i, item in enumerate(between) if mask.match(item)]
            if not masked or any(unmask.match(item)
                                 for item in between[masked[-1] + 1:]):
                failures.append(
                    "issue #846 regression: %s returns after %s without "
                    "setting DAIF.I again" % (IRQ_RETURN_HOOK, RETRANSMIT_PASS))
                break
    edges = call_graph(insns)
    seen = set()
    stack = [STACK_SWITCH_HOOK]
    while stack:
        fn = stack.pop()
        if fn in seen:
            continue
        seen.add(fn)
        if fn == RETRANSMIT_PASS:
            failures.append(
                "issue #846 regression: %s reaches %s, so every syscall "
                "return would run the TCP retransmit pass" %
                (STACK_SWITCH_HOOK, RETRANSMIT_PASS))
            break
        stack.extend(edges.get(fn, ()))
    return failures


# GitHub issue #920: the IRQ mask is the GIC priority mask, which is per CPU,
# not per frame. Every eret to EL0 must reset it to unmasked, or EL0 runs with
# its ordinary interrupts held at the GIC. An eret is an EL0 return unless its
# function is one of the EL1 returns below. Each EL0 eret must be preceded,
# since the function's previous eret, by a call to irq_mask_reset_el0 or to
# the stack-handoff hook, and the hook itself must call irq_mask_reset_el0.
EL1_ERET_FUNCTIONS = {
    "el1_current_irq_entry": "returns to the interrupted EL1 context",
    "el1_current_sync_entry": "returns to the interrupted EL1 context",
    "el2_drop_to_el1": "cold boot, EL2 to EL1",
}
PMR_RESET = "irq_mask_reset_el0"


def check_el0_return_resets_pmr(insns):
    failures = []
    bodies = {}
    for _, text, fn in insns:
        bodies.setdefault(fn, []).append(text)
    calls = lambda text, name: re.match(r"^bl\s+.*<%s>$" % name, text)
    hook = bodies.get(STACK_SWITCH_HOOK)
    if hook is None or not any(calls(t, PMR_RESET) for t in hook):
        failures.append("issue #920 regression: %s does not call %s, so an "
                        "EL0 return through it may leave the GIC priority "
                        "mask raised" % (STACK_SWITCH_HOOK, PMR_RESET))
    # GitHub issue #846: the interrupt return's wrapper runs the retransmit
    # pass after the hook, so it must reset the mask again after the pass.
    wrapper = bodies.get(IRQ_RETURN_HOOK, [])
    pass_calls = [i for i, t in enumerate(wrapper) if calls(t, RETRANSMIT_PASS)]
    if not pass_calls or not any(calls(t, PMR_RESET)
                                 for t in wrapper[pass_calls[-1] + 1:]):
        failures.append("issue #920 regression: %s does not call %s after "
                        "%s, so an EL0 return through it may leave the GIC "
                        "priority mask raised"
                        % (IRQ_RETURN_HOOK, PMR_RESET, RETRANSMIT_PASS))
    from check_slot_pool_entries import SELECTED_HOOK
    selected = bodies.get(SELECTED_HOOK)
    if selected is not None and not any(calls(t, PMR_RESET) for t in selected):
        failures.append("selected EL0 restore: its hook does not reset PMR")
    checked = 0
    for fn, body in bodies.items():
        if fn in EL1_ERET_FUNCTIONS:
            continue
        reset = False
        for text in body:
            if (calls(text, PMR_RESET) or calls(text, STACK_SWITCH_HOOK) or
                    calls(text, IRQ_RETURN_HOOK) or calls(text, SELECTED_HOOK)):
                reset = True
            if re.match(r"^eret$", text):
                checked += 1
                if not reset:
                    failures.append(
                        "issue #920 regression: %s returns to EL0 with no "
                        "call to %s or %s before its eret; EL0 would run "
                        "with the GIC priority mask possibly raised"
                        % (fn, PMR_RESET, STACK_SWITCH_HOOK))
                reset = False
    if checked == 0:
        failures.append("issue #920: no EL0 eret was found, so the priority "
                        "mask reset was checked against nothing")
    return failures


STOP_ENTRIES = ("kernel_invariant_stop_asm", "kernel_invariant_stop_with_frame_asm")


def check_invariant_stop_capture(insns):
    """Pin the trusted LR capture and the supported direct-call ABI."""
    failures = []
    for entry in STOP_ENTRIES:
        body = [re.sub(r"\s+", " ", text.split("//", 1)[0]).strip().lower()
                for _, text, function in insns if function == entry]
        context = "mov x1, xzr" if entry == STOP_ENTRIES[0] else "mov x1, x0"
        if (len(body) != 5 or body[:4] != ["msr daifset, #0xf", "mov x2, x30",
                                         context, "mov x0, #0x1"] or
                not re.fullmatch(r"b 0x[0-9a-f]+ <kernel_invariant_evidence>", body[-1])):
            failures.append(f"explicit stop {entry}: incoming LR/origin capture unverified")
    # Only a branch reaches a stop. objdump also labels an adrp page or an
    # adr/ldr literal with the nearest symbol, so a jump table that happens
    # to sit in the stop's page reads as `<kernel_invariant_stop_asm+0x4>`
    # without referring to it.
    branch = re.compile(r"(?:bl?|b\.\w+|cbn?z|tbn?z)\s")
    for address, text, _ in insns:
        if not branch.match(text):
            continue
        if any(re.search(r"<" + entry + r"(?:[+>])", text) for entry in STOP_ENTRIES):
            if not re.fullmatch(r"bl\s+0x[0-9a-f]+ <kernel_invariant_stop(?:_with_frame)?_asm>", text):
                failures.append(f"explicit stop at 0x{address:x}: unsupported call instruction")
    return failures


# GitHub issue #746: the page allocator's MMU-off entry points run on
# Device memory, where an unaligned access faults. LLVM merged two
# adjacent 8-byte zero stores into one 128-bit `str q0, [x19, x8]` at an
# 8-mod-16 offset of the 16-aligned pool; the RPi5 then never printed a
# byte (QEMU does not enforce the alignment). A q-register store in these
# functions must use an immediate offset that is a multiple of 16.
MMU_OFF_ALLOCATOR_FUNCTIONS = (
    "page_allocator_init", "page_allocator_init_with",
    "page_alloc_contiguous_boot", "page_alloc_contiguous_locked",
    "page_run_claim",
)


# GitHub issue #762: every function an `!{mmu_off}` root reaches, read from
# the compiler's call graph (main.o.facts/callgraph.tsv, docs/CALL_GRAPH.md):
# the compiler compiles these +strict-align, and this check is the
# backstop over the same set rather than over a hand list.
def mmu_off_reachable(callgraph_path):
    rows = {}
    with open(callgraph_path) as handle:
        lines = [line.rstrip("\n") for line in handle if not line.startswith("#")]
    header = lines[0].split("\t")
    name_at = header.index("name")
    declared_at = header.index("declared")
    callees_at = header.index("callees")
    roots = []
    for line in lines[1:]:
        fields = line.split("\t")
        callees = [] if fields[callees_at] == "-" else [
            c.split("@", 1)[0] for c in fields[callees_at].split(",")]
        rows[fields[name_at]] = callees
        if "mmu_off" in fields[declared_at].split(","):
            roots.append(fields[name_at])
    seen = set()
    stack = list(roots)
    while stack:
        name = stack.pop()
        if name in seen:
            continue
        seen.add(name)
        stack.extend(rows.get(name, []))
    return roots, seen
Q_STORE_RE = re.compile(r"^(?:str|stur|stp|stnp)\s+q\d+,(?:\s*q\d+,)?\s*\[(.*?)\]")


def check_mmu_off_vector_stores(insns, mmu_off_functions=None):
    failures = []
    seen = set()
    checked = set(MMU_OFF_ALLOCATOR_FUNCTIONS)
    if mmu_off_functions is not None:
        missing = checked - mmu_off_functions
        if missing:
            failures.append(
                "issue #762: the call graph's MMU-off set lacks %s, which the "
                "#746 list names" % ", ".join(sorted(missing)))
        checked |= mmu_off_functions
    for address, text, function in insns:
        if function not in checked:
            continue
        seen.add(function)
        m = Q_STORE_RE.match(text)
        if not m:
            continue
        operands = [part.strip() for part in m.group(1).split(",")]
        offset = 0
        if len(operands) == 2 and operands[1].startswith("#"):
            offset = int(operands[1][1:], 0)
        elif len(operands) != 1:
            failures.append(
                "issue #746: %s stores a q register through a register "
                "offset at 0x%x (%s); with the MMU off that address may be "
                "8-mod-16 and fault on Device memory" % (function, address, text))
            continue
        if offset % 16 != 0:
            failures.append(
                "issue #746: %s stores a q register at an offset %d that is "
                "not a multiple of 16 at 0x%x (%s)" % (function, offset, address, text))
    for function in ("page_allocator_init_with", "page_alloc_contiguous_boot"):
        if function not in seen:
            failures.append("issue #746: %s is absent; the MMU-off vector store "
                            "check examined nothing" % function)
    return failures


# GitHub issue #1133 ("assembly is a leaf", DECISIONS 2026-10-25): a value
# that crosses hand-written assembly loses its type, so assembly may enter
# Takibi only at a declared entry point -- the Makefile's KERNEL_ASM_ENTRIES,
# the same list the compiler's unused-function check is given. Read from the
# assembly objects' own relocations: every symbol an assembly object
# references and no assembly object defines, that the Takibi object defines
# as a function, must be declared; and every declared entry must still be
# referenced, so retiring a call from assembly retires its entry too (the
# shape #1080 left behind: user_entry.S's action 8 called back into
# kernel_syscall_child_exec_return, and the entry would otherwise have
# outlived the call). The symbols below are compiler-generated assembly,
# not Takibi functions, and are referenced by name for that reason.
#
# Each exemption holds for one assembly object and a stated number of
# relocations, or None for any number; anything else is an undeclared entry
# like any other, and an exemption nothing uses any more is refused (#1333).
ASM_GENERATED_SYMBOLS = {
    # The exception vector table exception_frame.tkb declares; entry.S
    # installs it in VBAR_EL1.
    "el1_vectors": ("entry.o", None),
    # The generated restore: the boot probe's real eret into a hand-made El1
    # frame enters it, and the frame's PC brings it back to that assembly's
    # own landing, which returns to its Takibi caller (#1194). Its one branch.
    "el0_context_resume": ("user_entry.o", 1),
}


def nm_symbols(obj):
    """(defined function names, defined names, undefined names) of `obj`."""
    out = subprocess.run(["llvm-nm-20", obj], check=True,
                         capture_output=True, text=True).stdout
    functions, defined, undefined = set(), set(), set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0] == "U":
            undefined.add(parts[1])
        elif len(parts) == 3:
            defined.add(parts[2])
            if parts[1] in ("T", "t"):
                functions.add(parts[2])
    return functions, defined, undefined


def relocation_counts(obj):
    """How many relocations of `obj` name each symbol."""
    out = subprocess.run(["llvm-objdump-20", "-r", obj], check=True,
                         capture_output=True, text=True).stdout
    counts = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[1].startswith("R_"):
            name = parts[2].split("+")[0].split("-")[0]
            counts[name] = counts.get(name, 0) + 1
    return counts


def asm_takibi_entry_problems(entries, takibi_symbols, asm_symbols,
                              relocations=None,
                              generated=ASM_GENERATED_SYMBOLS):
    """Problems with assembly's calls into Takibi.

    `takibi_symbols` is the Takibi object's function names; `asm_symbols`
    maps each assembly object to its (defined, undefined) names;
    `relocations` maps each object to relocation_counts, to hold a generated
    symbol to its stated number of references; `generated` is the exemption
    table."""
    relocations = relocations or {}
    asm_defined = set()
    for defined, _ in asm_symbols.values():
        asm_defined |= defined
    problems = []
    referenced = set()
    generated_used = set()
    for obj, (_, undefined) in sorted(asm_symbols.items()):
        for name in sorted(undefined - asm_defined):
            if name not in takibi_symbols:
                continue
            allowed = generated.get(name)
            if allowed is not None and os.path.basename(obj) == allowed[0]:
                generated_used.add(name)
                count = relocations.get(obj, {}).get(name)
                if allowed[1] is not None and count != allowed[1]:
                    problems.append(
                        f"{obj} references the generated {name} {count} times, "
                        f"not the {allowed[1]} it is allowed (#1333): assembly "
                        "is a leaf (#1133)")
                continue
            referenced.add(name)
            if name not in entries:
                problems.append(
                    f"{obj} enters Takibi at {name}, which is not a declared "
                    "assembly entry (KERNEL_ASM_ENTRIES): assembly is a leaf "
                    "(#1133); declare it only after review")
    for name in sorted(entries - referenced):
        problems.append(
            f"{name} is a declared assembly entry (KERNEL_ASM_ENTRIES) that "
            "no assembly object references any more; remove it")
    for name, (obj, _) in sorted(generated.items()):
        if name in takibi_symbols and name not in generated_used:
            problems.append(
                f"the generated {name} is exempted for {obj}, which no longer "
                "references it; remove the exemption")
    return problems


def check_asm_takibi_entries(entries, takibi_object, asm_objects):
    takibi_functions, _, _ = nm_symbols(takibi_object)
    asm_symbols = {}
    relocations = {}
    for obj in asm_objects:
        _, defined, undefined = nm_symbols(obj)
        asm_symbols[obj] = (defined, undefined)
        relocations[obj] = relocation_counts(obj)
    return asm_takibi_entry_problems(set(entries), takibi_functions,
                                     asm_symbols, relocations)


def asm_takibi_entry_controls():
    """The entry rule must refuse both shapes it exists for."""
    asm = {"user_entry.o": ({"el0_sync_body"},
                            {"kernel_syscall_dispatch", "boot_stack_top"})}
    takibi = {"kernel_syscall_dispatch", "kernel_syscall_child_exec_return"}
    failures = []
    if asm_takibi_entry_problems({"kernel_syscall_dispatch"}, takibi, asm):
        failures.append("asm-entry control: a declared entry was refused")
    undeclared = {"user_entry.o": ({"el0_sync_body"},
                                   {"kernel_syscall_dispatch",
                                    "kernel_syscall_child_exec_return"})}
    if not asm_takibi_entry_problems({"kernel_syscall_dispatch"}, takibi,
                                     undeclared):
        failures.append("asm-entry control: an undeclared entry was accepted")
    if not asm_takibi_entry_problems(
            {"kernel_syscall_dispatch", "kernel_syscall_child_exec_return"},
            takibi, asm):
        failures.append("asm-entry control: a stale entry was accepted")
    # The generated-symbol exemption (#1333): its object and its count pass;
    # another object, a second reference and a retired probe do not.
    generated = {"el1_vectors", "el0_context_resume"}
    probe = {"build/entry.o": (set(), {"el1_vectors"}),
             "build/user_entry.o": (set(), {"el0_context_resume"})}
    one = {"build/user_entry.o": {"el0_context_resume": 1}}
    if asm_takibi_entry_problems(set(), generated, probe, one):
        failures.append("asm-entry control: the probe's own branch was refused")
    elsewhere = dict(probe)
    elsewhere["build/fpsimd.o"] = (set(), {"el0_context_resume"})
    if not asm_takibi_entry_problems(set(), generated, elsewhere, one):
        failures.append("asm-entry control: another object's branch to the "
                        "generated restore was accepted")
    if not asm_takibi_entry_problems(
            set(), generated, probe,
            {"build/user_entry.o": {"el0_context_resume": 2}}):
        failures.append("asm-entry control: a second branch in the probe's "
                        "object was accepted")
    retired = {"build/entry.o": (set(), {"el1_vectors"})}
    if not asm_takibi_entry_problems(set(), generated, retired, one):
        failures.append("asm-entry control: an unused exemption was accepted")
    return failures


def check_mmu_off_from_graph(insns, takibi_object):
    """The #762 set: every MMU-off-reachable function in the Takibi
    object's call graph, which must include the #746 list."""
    graph = takibi_object + ".facts/callgraph.tsv"
    if not os.path.exists(graph):
        return [f"issue #762: {graph} is missing; the MMU-off set comes from it"]
    roots, reachable = mmu_off_reachable(graph)
    if not roots:
        return [f"issue #762: {graph} names no !{{mmu_off}} root"]
    return check_mmu_off_vector_stores(insns, reachable)


# GitHub issue #1769: ESR_EL1 is per CPU, not part of the saved frame. Once
# an exception path has unmasked IRQs, a real EL1 preemption window may
# switch the task out and another task's exception on that CPU overwrite
# it, so a syndrome must be read while IRQs are still masked and carried in
# a register. Two shapes are refused: an `mrs ESR_EL1` in the straight-line
# run after `msr DAIFClr` (before any branch, call or DAIFSet), and a `wfe`
# retry that branches straight to an `mrs ESR_EL1` (the retry runs with
# IRQs open).
BRANCH_RE = re.compile(r"^(b|bl|br|blr|ret|eret|cbz|cbnz|tbz|tbnz|b\.\w+)\b")
ESR_READ_RE = re.compile(r"^mrs\s+\w+,\s*ESR_EL1$", re.IGNORECASE)


def check_esr_read_masked(insns):
    failures = []
    by_addr = {addr: text for addr, text, _ in insns}
    open_run = False
    previous_fn = None
    for i, (addr, text, fn) in enumerate(insns):
        if fn != previous_fn:
            open_run, previous_fn = False, fn
        if re.match(r"^msr\s+DAIFClr,", text):
            open_run = True
            continue
        if re.match(r"^msr\s+DAIFSet,", text) or BRANCH_RE.match(text):
            open_run = False
        if open_run and ESR_READ_RE.match(text):
            failures.append(
                "%s at 0x%x: ESR_EL1 read after `msr DAIFClr` (GitHub issue "
                "#1769): read it while IRQs are masked and keep it in a "
                "register" % (fn, addr))
        if text == "wfe" and i + 1 < len(insns):
            m = re.match(r"^b\s+0x([0-9a-f]+)\b", insns[i + 1][1])
            if m and ESR_READ_RE.match(by_addr.get(int(m.group(1), 16), "")):
                failures.append(
                    "%s at 0x%x: a wfe retry branches to an ESR_EL1 read with "
                    "IRQs open (GitHub issue #1769)" % (fn, addr))
    return failures


def esr_read_masked_controls():
    fn = "el0_sync_body"
    nominal = [
        (0x100, "mrs x0, ESR_EL1", fn),
        (0x104, "msr DAIFClr, #0x2", fn),
        (0x108, "ldr x1, [sp, #64]", fn),
        (0x10C, "bl 0x900 <kernel_syscall_dispatch>", fn),
        (0x110, "wfe", fn),
        (0x114, "movz x0, #0x5400, lsl #16", fn),
        (0x118, "b 0x108 <el0_sync_body+0x8>", fn),
    ]
    if check_esr_read_masked(nominal):
        return ["ESR masked-read control: the fixed entry was refused"]
    reread = [*nominal[:2], (0x106, "mrs x0, ESR_EL1", fn), *nominal[2:]]
    retry = [*nominal[:5], (0x114, "b 0x100 <el0_sync_body>", fn)]
    for control in (reread, retry):
        if not check_esr_read_masked(control):
            return ["ESR masked-read control: a stale ESR_EL1 read was accepted"]
    return []


# GitHub issues #2737 and #2738: the irq-wait build check takes these
# entries from el0_sync_body as open, which it cannot see for itself.
OPEN_AFTER_DAIFCLR = (
    "kernel_syscall_dispatch", "kernel_el0_fault_dispatch",
    "kernel_process_handle_el0_data_abort",
)


# Each call of one must follow `msr DAIFClr` with no branch or DAIFSet between,
# in the order of the linked text. A branch from a masked path into that run is
# not followed.
def check_open_calls(insns):
    called = {name: 0 for name in OPEN_AFTER_DAIFCLR}
    failures = []
    open_run = False
    call = re.compile(r"^bl\s+0x[0-9a-f]+\s+<([\w.$]+)>$")
    for address, text, fn in insns:
        if fn != "el0_sync_body":
            open_run = False
            continue
        if re.match(r"^msr\s+DAIFClr,", text):
            open_run = True
            continue
        match = call.match(text)
        if match and match.group(1) in called:
            called[match.group(1)] += 1
            if not open_run:
                failures.append(
                    "el0_sync_body at 0x%x: %s is called with no `msr "
                    "DAIFClr` before it; the irq-wait check takes "
                    "it as entered with IRQs open (GitHub issue #2738)"
                    % (address, match.group(1)))
        if re.match(r"^msr\s+DAIFSet,", text) or BRANCH_RE.match(text):
            open_run = False
    failures += ["el0_sync_body calls no %s, which the irq-wait check takes "
                 "as an open entry from it" % name
                 for name, count in called.items() if count == 0]
    return failures


def open_calls_controls():
    fn = "el0_sync_body"
    nominal = []
    for name in OPEN_AFTER_DAIFCLR:
        nominal += [(0x100 + len(nominal), "msr DAIFClr, #0x2", fn),
                    (0x101 + len(nominal), "mov x2, sp", fn),
                    (0x102 + len(nominal), "bl 0x900 <%s>" % name, fn)]
    if check_open_calls(nominal):
        return ["open-call control: the fixed entry was refused"]
    masked = nominal[1:]
    remasked = [nominal[0], (0x101, "msr DAIFSet, #0x2", fn), *nominal[2:]]
    for control in (masked, remasked, nominal[:-1]):
        if not check_open_calls(control):
            return ["open-call control: a masked or missing call was accepted"]
    return []


def main():
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "--pan-leaves-only":
        failures = check_pan_leaf_frame(args[1])
        for failure in failures:
            print(f"FAIL kernel/PAN-leaf-frame: {failure}", file=sys.stderr)
        return 1 if failures else 0
    ext2_reader_drop = "--ext2-reader-drop" in args
    if ext2_reader_drop:
        args.remove("--ext2-reader-drop")
    entries = None
    takibi_object = None
    asm_objects = []
    if "--asm-entries" in args:
        at = args.index("--asm-entries")
        tail = args[at:]
        args = args[:at]
        try:
            entries = tail[1].split()
            if tail[2] != "--takibi-object":
                raise IndexError
            takibi_object = tail[3]
            asm_objects = tail[4:]
        except IndexError:
            asm_objects = []
        if not asm_objects:
            print("usage: ... --asm-entries \"NAMES\" --takibi-object "
                  "MAIN.o ASM.o...", file=sys.stderr)
            return 1
    if len(args) != 2:
        print(
            "usage: buildcheck_kernel_asm_invariants.py <kernel.elf> "
            "<expected_device_block_uxn_pxn_count> "
            "[--ext2-reader-drop] [--asm-entries \"NAMES\" --takibi-object MAIN.o ASM.o...]",
            file=sys.stderr,
        )
        return 1
    elf_path = args[0]
    expected_uxn_and_pxn_count = int(args[1])
    insns = parse_instructions(objdump_lines(elf_path))
    entry_failures = []
    if entries is not None:
        entry_failures = (asm_takibi_entry_controls() +
                          check_asm_takibi_entries(entries, takibi_object,
                                                   asm_objects))
    failures = (
        entry_failures
        + check_invariant_stop_capture(insns)
        + check_uxn(insns, expected_uxn_and_pxn_count)
        + check_identity_table_publication(insns)
        + (check_ext2_reader_drop(insns) if ext2_reader_drop else [])
        + check_eret_daif_mask(insns)
        + check_spinlock_is_atomic(insns, elf_path)
        + check_sctlr_allows_normal_memory_unaligned_access(insns)
        + check_sctlr_sets_wxn(insns)
        + check_sctlr_clears_span(insns)
        + check_pan_writes(insns)
        + check_pan_leaf_frame(elf_path)
        + check_mutex_masks_before_taking(insns)
        + esr_read_masked_controls()
        + check_esr_read_masked(insns)
        + check_tlb_invalidate_all_is_broadcast(insns)
        + check_timer_tick_sends_no_sev(insns)
        + check_firmware_request_cleaned(insns, elf_path)
        + check_live_write_order(
            insns, LIVE_STORES | (RPI5_LIVE_STORES if "rpi5" in elf_path else {}))
        + check_first_field_order(insns, FIRST_FIELD_SNAPSHOTS)
        + check_tick_count_barriers(insns)
        + (check_first_field_order(insns, RPI5_FIRST_FIELD_SNAPSHOTS) if "rpi5" in elf_path else [])
        + check_process_stack_cache_dispatch(insns)
        + check_process_stack_retirement(insns)
        + check_crash_snapshot_output(insns)
        + check_user_l3_retirement(insns)
        + check_exception_stacks_are_per_core(insns)
        + check_process_stack_handoff_hook(insns)
        + selected_el0_edge_controls()
        + check_selected_el0_restore(insns, takibi_object)
        + ordinary_context_leaf_controls()
        + check_ordinary_context_leaves(insns)
        + ordinary_context_predecessor_controls()
        + check_ordinary_context_predecessors(insns)
        + close_slot_argument_controls()
        + check_close_slot_arguments(insns)
        + check_close_slot_layout(insns, takibi_object)
        + selected_close_slot_controls()
        + check_selected_close_slot(insns, takibi_object)
        + close_slot_order_controls()
        + check_close_slot_order(insns)
        + check_el0_return_resets_pmr(expand_arch_wrappers(insns))
        + open_calls_controls()
        + check_open_calls(insns)
        + (check_mmu_off_from_graph(insns, takibi_object)
           if takibi_object is not None
           else check_mmu_off_vector_stores(insns))
    )
    if failures:
        for f in failures:
            print("FAIL kernel/asm-invariants: %s" % f, file=sys.stderr)
        return 1
    report_pass("kernel/asm-invariants", "UXN identity-block bits, boot identity-table publication barrier, eret DAIF.I "
          "masking, SCTLR_EL1.A clear, WXN set and SPAN clear, PSTATE.PAN written only by the user-access leaves, the user window opening with an ISB (#2106), the spinlock's "
          "target-selected compare-exchange, mutex_acquire masking "
          "before it takes, the whole-TLB invalidate broadcasting "
          "while MMU activation stays local, no timer tick sending SEV (#1675), the RPi5 firmware request cleaned before its buffer is invalidated (#2322), a barrier between a virtqueue's entries and its avail.idx (#2047), the declared first field of a device snapshot read before a barrier, an invalidate and the rest (#2493), a tick's count between two full barriers (#2375), mapped stack retirement "
          "ordering before backing or table return, bulk L3 return behind its ASID guard, "
          "the exact crash snapshot output extent, and every exception entry "
          "switching to a stack of its own core, the syscall, fault and data-abort "
          "handlers called with IRQs open (#2738), with every EL0 process "
          "return crossing the physical stack-handoff hook and resetting the GIC priority mask (only the interrupt return reaching the TCP retransmit pass), and no misaligned "
          "q-register store in the MMU-off page allocator, all verified "
          "statically" + (", and assembly entering Takibi only at its %d "
          "declared entries (#1133)" % len(entries) if entries is not None
          else "") + (", and the normal ext2 reader-drop decrement and wake ordering"
          if ext2_reader_drop else ""),
                insns=len(insns))
    return 0


if __name__ == "__main__":
    sys.exit(main())
