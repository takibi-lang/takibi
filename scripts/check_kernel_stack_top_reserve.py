#!/usr/bin/env python3
"""Every kernel stack keeps its preempt word in the last 16 bytes of its run.

GitHub issue #638 (maintainer, option A): a preempt count kept per stack
lives at the top of each stack's 0x8000-aligned run, where sp | 0x7fff finds
it from any address on that stack, and the poison scan of the half below the
stack keeps its whole range. That holds only while every stack's top, where
SP stands when the stack is empty, is the run's end less 16 and no frame is
placed above it:

- in each linker script, each of boot_stack_top, secondary_stack_top,
  overflow_stack_top and irq_stack_top is defined once, as `. - 16`, at
  the end of its run;
- kernel/kernel/process.tkb defines KERNEL_STACK_TOP_RESERVE as 16, places
  a process's first saved SP and its first frames below it, and zeroes the
  word when it fills a fresh stack with poison;
- both arm64 entry files zero the word of each stack a core stands on before
  anything runs on it, and riscv's zeroes the word of every static run before
  it takes a stack (#2514: only the board's RAM is not 0 at power-on);
- (no longer here: every idle entry resetting the idle stack's word before
  the loop is the compiler's since #1380 -- kernel_idle_loop takes the
  linear IdleStackClean that only preempt_count_idle_reset mints);
- every IRQ exception_entry runs its handler on irq_stack_top, and the
  compiler's dispatch-stack sequence zeroes that stack's word on an entry
  that is not nested: a tick that switched leaves its span raised there
  (#1382).

Reads tracked files only. A self-test plants each break in a copy of the
text and expects it to be refused.
"""

import re
import sys
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent
LINKERS = ("kernel/arch/arm64/boot/link.ld",
           "kernel/arch/arm64/boot/link_qemu.ld",
           "kernel/tests/riscv32_core/link_core_qemu.ld",
           "kernel/tests/riscv32_core/link_core_soc_i9.ld")
ENTRIES = ("kernel/arch/arm64/boot/entry.S",
           "kernel/arch/arm64/boot/entry_qemu.S")
RISCV_ENTRY = "kernel/arch/riscv/boot/entry.S"
RISCV_CLEAR = """    la    t0, boot_stack_run_bottom
    la    t1, percpu_stack_end
    li    t2, 0x8000
4:  bgeu  t0, t1, 5f
    add   t0, t0, t2
    sw    zero, -16(t0)
    j     4b
5:
"""
PROCESS = "kernel/kernel/process.tkb"
EXCEPTION_FRAME = "kernel/arch/arm64/kernel/exception_frame.tkb"
CODEGEN = "lib/llvm_gen.ml"
IRQ_RESET = '\\tmov\\tsp, x1\\n\\tstr\\txzr, [x1]\\n.L%s_nested:'
TOPS = ("boot_stack_top", "secondary_stack_top", "overflow_stack_top",
        "irq_stack_top")
RESERVE = 16


def linker_errors(name, text):
    errors = []
    for top in TOPS:
        found = re.findall(r"\b" + top + r"\s*=\s*\.\s*-\s*(\d+)\s*;", text)
        if len(found) != 1 or int(found[0]) != RESERVE:
            errors.append(f"{name}: {top} is not the end of its run less "
                          f"{RESERVE}")
    return errors


def process_errors(text):
    errors = []
    if not re.search(r"const KERNEL_STACK_TOP_RESERVE: usize = %d;" % RESERVE,
                     text):
        errors.append(f"{PROCESS}: KERNEL_STACK_TOP_RESERVE is not {RESERVE}")
    # A first frame or saved SP at the run's very end would sit on the word.
    if re.search(r"KERNEL_PROCESS_STACK_SIZE\s*-\s*EXC_CONTEXT_SIZE", text):
        errors.append(f"{PROCESS}: a frame is placed at the stack's end, over "
                      "the preempt word")
    if re.search(r"process_saved_frame_set\w*\([^;]*?,\s*bottom \+ "
                 r"KERNEL_PROCESS_STACK_SIZE\);", text):
        errors.append(f"{PROCESS}: a first saved SP is the stack's end, so "
                      "the first push would overwrite the preempt word")
    if "KERNEL_STACK_RUN_BYTES - KERNEL_STACK_TOP_RESERVE" not in text:
        errors.append(f"{PROCESS}: a fresh stack's preempt word is not zeroed "
                      "after the poison fill")
    return errors


def entry_errors(name, text):
    errors = []
    if text.count("    str     xzr, [x0]\n") != 2:
        errors.append(f"{name}: the boot and secondary stacks' preempt "
                      "words are not both zeroed")
    for top in ("overflow_stack_top", "irq_stack_top"):
        if text.count(f"add     x9, x9, :lo12:{top}\n    str     xzr, [x9") != 2:
            errors.append(f"{name}: {top}'s preempt word is not zeroed on "
                          "every core")
    return errors


def riscv_entry_errors(text):
    clear, stack = text.find(RISCV_CLEAR), text.find("    la    sp, ")
    if clear < 0 or stack < clear:
        return [f"{RISCV_ENTRY}: the static stacks' preempt words are not all "
                "zeroed before a stack is taken"]
    return []


def irq_entry_errors(frame_text, codegen_text):
    errors = []
    entries = re.findall(r"exception_entry (\w+) \{(.*?)\n\}", frame_text, re.S)
    irq = [(n, b) for n, b in entries if re.search(r"dispatch:\s*\w*irq_dispatch", b)]
    if not irq:
        errors.append(f"{EXCEPTION_FRAME}: no IRQ exception_entry found")
    for name, body in irq:
        if not re.search(r"\n\s*dispatch_stack:\s*irq_stack_top;", body):
            errors.append(f"{EXCEPTION_FRAME}: {name} does not run its handler "
                          "on irq_stack_top, whose preempt word the entry resets")
    if IRQ_RESET not in codegen_text:
        errors.append(f"{CODEGEN}: the dispatch-stack entry no longer zeroes "
                      "the stack's preempt word when it is not nested")
    return errors


def check(files):
    errors = irq_entry_errors(files[EXCEPTION_FRAME], files[CODEGEN])
    for name in LINKERS:
        errors += linker_errors(name, files[name])
    errors += process_errors(files[PROCESS])
    for name in ENTRIES:
        errors += entry_errors(name, files[name])
    return errors + riscv_entry_errors(files[RISCV_ENTRY])


def self_test(files):
    plants = [
        (LINKERS[0], "boot_stack_top = . - 16;", "boot_stack_top = .;"),
        (LINKERS[1], "irq_stack_top = . - 16;", "irq_stack_top = . - 8;"),
        (LINKERS[3], "overflow_stack_top = . - 16;", "overflow_stack_top = .;"),
        (RISCV_ENTRY, "    sw    zero, -16(t0)\n", ""),
        (RISCV_ENTRY, "_start:\n", "_start:\n    la    sp, stack_top\n"),
        (PROCESS, "KERNEL_PROCESS_STACK_SIZE - KERNEL_STACK_TOP_RESERVE - "
                  "EXC_CONTEXT_SIZE",
         "KERNEL_PROCESS_STACK_SIZE - EXC_CONTEXT_SIZE"),
        (PROCESS, "creating, bottom + KERNEL_PROCESS_STACK_SIZE - "
                  "KERNEL_STACK_TOP_RESERVE);",
         "creating, bottom + KERNEL_PROCESS_STACK_SIZE);"),
        (ENTRIES[0], ":lo12:irq_stack_top\n    str     xzr, [x9, x0]",
         ":lo12:irq_stack_top\n    nop"),
        (ENTRIES[1], "    str     xzr, [x0]\n", ""),
        (EXCEPTION_FRAME, "dispatch_stack: irq_stack_top;", ""),
        (CODEGEN, IRQ_RESET, IRQ_RESET.replace("\\tstr\\txzr, [x1]\\n", "")),
    ]
    refused = 0
    for name, before, after in plants:
        if before not in files[name]:
            return f"control anchor missing in {name}: {before!r}", refused
        copy = dict(files)
        copy[name] = files[name].replace(before, after, 1)
        if not check(copy):
            return f"a planted break in {name} was accepted", refused
        refused += 1
    return None, refused


def main():
    files = {name: (ROOT / name).read_text()
             for name in LINKERS + ENTRIES + (RISCV_ENTRY, PROCESS, EXCEPTION_FRAME, CODEGEN)}
    errors = check(files)
    for error in errors:
        print(f"ERROR kernel-stack-top-reserve: {error}")
    if errors:
        print("FAIL kernel-stack-top-reserve: a stack's top no longer "
              "leaves room for its preempt word")
        return 1
    failure, refused = self_test(files)
    if failure:
        print(f"FAIL kernel-stack-top-reserve controls: {failure}")
        return 1
    report_pass("kernel-stack-top-reserve",
                "every stack top in the linker scripts, the process stack "
                "and the entry files leaves the last 16 bytes of its run to "
                "its preempt word; planted breaks refused",
                stack_tops=len(TOPS) * len(LINKERS),
                files=len(files), controls=refused)
    return 0


if __name__ == "__main__":
    sys.exit(main())
