#!/usr/bin/env python3
"""GitHub issue #2737: kernel assembly changes the interrupt mask only in the
listed entry files.

Part of the final form the maintainer fixed on the issue (2026-12-27): every
other mask and unmask is a typed operation (the instruction builtins of
lib/instr_spec.ml), which the compiler sees and an assembly file hides.

Judged: every .S, .s and .inc file under kernel/, comments and string literals
blanked. Refused outside ENTRY_FILES:

- AArch64: `msr` to DAIF, DAIFSet, DAIFClr, ALLINT, ICC_PMR_EL1 (the GIC
  priority mask), a register spelled by its encoding (`s3_...`) or by a macro
  argument; `eret`, `eretaa`, `eretab`, `drps`;
- x86-64: `cli`, `sti`, `popf`, `iret`, `sysret`, `sysexit`;
- RISC-V: a CSR write to sstatus, mstatus, sie or mie (or to a macro
  argument), whatever bits it writes; `sret`, `mret`.

An exception return is one of them: it loads the mask from the saved state.
OTHER_BITS grants single instructions that write a status register for
another bit, each with its exact count. A file that includes a listed file
can expand its macros, so it must be listed too; and an include of anything
but .S, .s or .inc would leave this check, so it is refused. A list entry
that no longer names a changed mask, or a count that differs, is stale.

Trusted, because this check is lexical: what each listed file does with the
mask; the value a register holds at an OTHER_BITS write; an instruction
written as data (`.inst`, `.word`); a register or CSR renamed by `#define` or
`.equ`; assembly outside kernel/; and the machine code the compiler emits.

Usage: check_asm_irq_mask.py [ROOT]   (default: the checkout)
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import asm_code_only, kernel_tree, per_file

CHECKOUT = Path(__file__).resolve().parent.parent
SUFFIXES = (".S", ".s", ".inc")

ENTRY_FILES = {
    "kernel/arch/amd64/boot/efi_entry.S":
        "UEFI entry: masks before it parks",
    "kernel/arch/arm64/boot/entry.S":
        "RPi5 boot and warm entries: mask, and eret into EL1",
    "kernel/arch/arm64/boot/entry_qemu.S":
        "QEMU boot entries: mask",
    "kernel/arch/arm64/kernel/exception_context.inc":
        "EXC_CONTEXT_RESTORE masks before it loads ELR and SPSR",
    "kernel/arch/arm64/kernel/user_entry.S":
        "exception, syscall and idle entries and their returns",
    "kernel/arch/riscv/boot/entry.S":
        "secondary hart park: enables SSIE so that wfi wakes",
    "kernel/arch/riscv/kernel/cpu_stop.S":
        "invariant stop entry: masks",
    "kernel/arch/riscv/kernel/user_entry.S":
        "trap and context entries and their returns",
    "kernel/tests/riscv32_kernel/rom/qemu_virt_rom.S":
        "boot ROM of the test machine: sets the mask and leaves by mret",
}

# (file, instruction with single blanks) -> (count, why it changes no mask)
OTHER_BITS = {
    ("kernel/arch/riscv/kernel/user_access.S", "csrc sstatus, t0"):
        (2, "clears sstatus.SUM, the user access window"),
    ("kernel/arch/riscv/kernel/user_access.S", "csrs sstatus, t0"):
        (1, "sets sstatus.SUM"),
    ("kernel/tests/riscv32_kernel/probes.S", "csrs sstatus, t0"):
        (1, "sets sstatus.SUM for the saved-frame probe"),
    ("kernel/tests/riscv32_kernel/probes.S", "csrc sstatus, t0"):
        (1, "clears sstatus.SUM after it"),
}

_START = r"(?<![\w.$])"
_END = r"(?![\w.$:])"
_STATUS = r"(?:sstatus|mstatus|sie|mie|0x100|0x104|0x300|0x304|\\\w+)"
MASK = re.compile(
    _START + r"(?:"
    r"msr[ \t]+(?:daif(?:set|clr)?|allint|icc_pmr_el1|s[0-3]_\w+|\\\w+)"
    r"|csr(?:w|s|c)i?[ \t]+" + _STATUS +
    r"|csrr(?:w|s|c)i?[ \t]+[\w\\]+[ \t]*,[ \t]*" + _STATUS +
    r"|(?:cli|sti|popf[wlqd]?|iret[wdq]?|sysret[lq]?|sysexit[lq]?"
    r"|eret|eretaa|eretab|drps|sret|mret)"
    r")" + _END, re.IGNORECASE)
STRING_LITERAL = re.compile(r'"(?:\\.|[^"\\\n])*"')
INCLUDE = re.compile(r'(?:\.include|^[ \t]*#include)[ \t]*["<]([^">\n]+)[">]',
                     re.MULTILINE)


@per_file
def scan(text: str) -> tuple:
    """((line, instruction) per mask change, (line, target) per include)."""
    code = asm_code_only(text.replace("\\\n", " \n"))

    def line_of(offset: int) -> int:
        return code.count("\n", 0, offset) + 1

    includes = tuple((line_of(m.start()), m.group(1)) for m in INCLUDE.finditer(code))
    bare = STRING_LITERAL.sub(lambda m: " " * len(m.group(0)), code)
    found = []
    for match in MASK.finditer(bare):
        # The whole statement, for an OTHER_BITS row.
        start = max(bare.rfind("\n", 0, match.start()),
                    bare.rfind(";", 0, match.start())) + 1
        end = re.compile(r"[\n;]|\Z").search(bare, match.end()).start()
        found.append((line_of(match.start()), " ".join(bare[start:end].split())))
    return tuple(found), includes


def problems(sources: dict, entries=ENTRY_FILES, other=OTHER_BITS) -> list:
    """`sources` maps a path relative to the checkout to its text."""
    found = []
    listed_names = {Path(path).name for path in entries}
    changing = set()
    counts = dict.fromkeys(other, 0)
    for path, text in sorted(sources.items()):
        changes, includes = scan(text)
        for line, target in includes:
            if not target.endswith(SUFFIXES):
                found.append(f"{path}:{line}: includes {target}, which this check "
                             "does not read; name it .inc")
            elif path not in entries and Path(target).name in listed_names:
                found.append(f"{path}:{line}: includes the listed entry file "
                             f"{target}, whose macros may change the mask")
        if changes and path in entries:
            changing.add(path)
            continue
        for line, instruction in changes:
            if (path, instruction) in counts:
                counts[path, instruction] += 1
            else:
                found.append(f"{path}:{line}: changes the interrupt mask outside "
                             f"the listed entry files: {instruction}")
    for path in sorted(set(entries) - changing):
        found.append(f"ENTRY_FILES lists {path}, which is missing or changes no "
                     "mask: stale")
    for key, (expected, _why) in sorted(other.items()):
        if counts[key] != expected:
            found.append(f"OTHER_BITS lists {expected} of `{key[1]}` in {key[0]}; "
                         f"found {counts[key]}")
    return found


def sources(root: Path) -> dict:
    return {path.relative_to(root).as_posix(): path.read_text(encoding="ascii")
            for suffix in SUFFIXES for path in kernel_tree(root, "*" + suffix)}


def main() -> int:
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else CHECKOUT
    read = sources(root)
    found = problems(read)
    if found:
        for problem in found:
            print(f"ERROR\tasm-irq-mask: {problem}")
        print("Mask and unmask through the typed operations of kernel/arch "
              "(GitHub issue #2737); a new entry file is listed in "
              "scripts/check_asm_irq_mask.py with why.")
        print(f"FAIL asm-irq-mask: {len(found)} problem(s)")
        return 1
    report_pass("asm-irq-mask",
                f"{len(read)} kernel assembly files change the interrupt mask only "
                f"in the {len(ENTRY_FILES)} listed entry files "
                f"({len(OTHER_BITS)} other-bit rows)",
                files=len(read), entries=len(ENTRY_FILES))
    return 0


if __name__ == "__main__":
    sys.exit(main())
