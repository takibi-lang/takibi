#!/usr/bin/env python3
"""GitHub issue #1551: no AArch64 system instruction and no EL register name
outside kernel/arch and kernel/platform; GitHub issue #2693: and no name of
the arm64 interrupt controller.

Arch-neutral kernel code reaches the CPU through the arch API
(kernel/arch/arm64/boot/cpu.tkb, kernel/arch/arm64/kernel/timer.tkb,
barrier.tkb, frame_ref.tkb, user_entry_extern.tkb), so a kernel/arch/riscv
tree can supply the other side without editing it (RISC-V port, #50; the
imports themselves are #1561).

Three rules, over the code of every kernel .tkb file outside those trees
(comments blanked by source_scan's lexer; string literals too for the first
two):

- an instruction builtin is any row of lib/instr_spec.ml with an Aarch64
  lowering, read from that table rather than listed here, so a new row is
  covered the day it is added; the parse must find the rows it knows of;
- an EL register name is an identifier that ends in `_el0`..`_el3` (any
  case, an `h`/`t` stack suffix included: `_EL1H`), or that names a system
  register anywhere (`frame_sp_el0_set`): a register the table reads or
  writes, a field of kernel/arch/arm64/kernel/exception_frame.tkb, or one of
  EXTRA_REGISTERS. An exception LEVEL is not a register: a name such as
  `frame_ref_from_el0_entry` says which level, as ExceptionLevel::El0 does,
  and stays legal.
- a controller name is a word of an identifier or of a string literal (words
  split at `_` and at a camel-case step) that names a GIC, one of its
  interrupt kinds or one of its registers. Neutral code holds an IrqLine and
  raises the test IPI (kernel/arch/arm64/kernel/irq_line.tkb). Two places may
  name the controller: the device-tree decoder of the GIC binding, and a QEMU
  platform test, which plays the platform.

Usage: check_arch_system_instructions.py [ROOT]   (default: the checkout)
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_only, code_skeleton, kernel_tree, per_file

CHECKOUT = Path(__file__).resolve().parent.parent
TABLE = Path("lib/instr_spec.ml")
FRAME = Path("kernel/arch/arm64/kernel/exception_frame.tkb")
ALLOWED_TREES = ("kernel/arch/", "kernel/platform/")
# Bare-metal test programs for one architecture (kernel/tests/riscv32_bare/,
# #1553): built alone for that target, never part of an arch-neutral image,
# so their instructions are the point of the test. Only a directory named
# <arch>_bare directly under kernel/tests is exempt.
BARE_TEST_TREE = re.compile(r"^kernel/tests/[a-z0-9]+_bare/")
# Where the third rule does not look (see above).
CONTROLLER_NAME_ALLOWED = ("kernel/boot/fdt.tkb", "kernel/tests/qemu/")
# SPI is left out: it is also a bus.
CONTROLLER_WORD = re.compile(
    r"gic[cd]?|gicv[0-9]|intid|sgi|sgis|sgir|ppi|ppis|eoir|"
    r"itargetsr|isenabler|icenabler|icpendr|ipriorityr", re.IGNORECASE)
NAME_WORD = re.compile(r"[A-Z]+(?![a-z])[0-9]*|[A-Z]?[a-z]+[0-9]*|[0-9]+")
STRING_LITERAL = re.compile(r'"(?:\\.|[^"\\\n])*"')

# Rows built by read/write1/bare carry an Aarch64 lowering; rv_bare, csrr and
# csrw build Riscv32-only rows and are not matched (the lookbehind and the
# helper names). A row spelled as a record names its lowerings itself.
HELPER_ROW = re.compile(r'(?<![A-Za-z0-9_])(?:read|write1|bare)\s+"([a-z0-9_]+)"')
RECORD_ROW = re.compile(r'\{\s*name\s*=\s*"([a-z0-9_]+)"\s*;[^}]*\bAarch64\b')
# Rows the table has held since #226/#1548; a parse that misses one has
# drifted from the table's shape and would pass by checking less.
KNOWN_ROWS = {"mrs_cntpct_el0", "mrs_daif", "msr_daifset_irq", "msr_daifclr_irq",
              "dsb_ish", "isb", "wfi", "tlbi_vmalle1is", "msr_ttbr0_el1",
              "smc4", "hvc4", "svc5"}

READ_REGISTER = re.compile(
    r'(?<![A-Za-z0-9_])read\s+"[a-z0-9_]+"\s+"([a-z0-9_]+)_el[0-3]"')
WRITE_REGISTER = re.compile(r"\bmsr\s+([a-z0-9_]+)_el[0-3]\b")
FRAME_FIELD = re.compile(r"\b([a-z0-9_]+)_el[0-3]\s*:")
# Registers the kernel reaches through assembly helpers rather than a table
# row (cache_geometry.S's CTR_EL0, the vector base, the second table base).
EXTRA_REGISTERS = {"ctr", "vbar", "ttbr1", "tpidr", "cpacr", "currentel"}
KNOWN_REGISTERS = {"sp", "elr", "spsr", "tpidr", "cntpct", "ttbr0", "sctlr"}

IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
EL_SUFFIX = re.compile(r"_el[0-3][ht]?$", re.IGNORECASE)


def aarch64_rows(table_text: str) -> set[str]:
    rows = set(HELPER_ROW.findall(table_text)) | set(RECORD_ROW.findall(table_text))
    missing = KNOWN_ROWS - rows
    if missing:
        raise SystemExit(
            f"FAIL arch-system-instructions: {TABLE} parse found no row for "
            f"{', '.join(sorted(missing))}; update this check's row patterns")
    return rows


def register_stems(table_text: str, frame_text: str) -> set[str]:
    stems = (set(READ_REGISTER.findall(table_text)) |
             set(WRITE_REGISTER.findall(table_text)) |
             set(FRAME_FIELD.findall(code_skeleton(frame_text))) | EXTRA_REGISTERS)
    missing = KNOWN_REGISTERS - stems
    if missing:
        raise SystemExit(
            f"FAIL arch-system-instructions: no register {', '.join(sorted(missing))} "
            f"parsed from {TABLE} and {FRAME}; update this check's patterns")
    return stems


def register_pattern(stems: set[str]) -> re.Pattern[str]:
    alternatives = "|".join(sorted(map(re.escape, stems), key=len, reverse=True))
    return re.compile(rf"(?:^|_)(?:{alternatives})_el[0-3][ht]?(?:_|$)", re.IGNORECASE)


@per_file
def violations(relative: str, text: str, rows: frozenset[str],
               registers: re.Pattern[str]) -> tuple[str, ...]:
    code = code_skeleton(text)
    found = []
    for match in IDENTIFIER.finditer(code):
        name = match.group()
        if name in rows:
            kind = "AArch64 system instruction"
        elif "_el" in name.lower() and (EL_SUFFIX.search(name) or registers.search(name)):
            kind = "EL register name"
        else:
            continue
        line = code.count("\n", 0, match.start()) + 1
        found.append(f"{relative}:{line}: {kind} {name}")
    if not relative.startswith(CONTROLLER_NAME_ALLOWED):
        found.extend(controller_names(relative, text))
    return tuple(found)


def controller_names(relative: str, text: str) -> list[str]:
    """The third rule: identifiers, then string literals."""
    found = []
    code = code_skeleton(text)
    kept = code_only(text)
    spans = [(match.start(), match.group()) for match in IDENTIFIER.finditer(code)]
    spans += [(match.start(), match.group()) for match in STRING_LITERAL.finditer(kept)]
    for start, span in spans:
        if any(CONTROLLER_WORD.fullmatch(word) for word in NAME_WORD.findall(span)):
            line = code.count("\n", 0, start) + 1
            found.append(f"{relative}:{line}: interrupt controller name {span}")
    return found


def main() -> int:
    return check(Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else CHECKOUT)


def check(root: Path) -> int:
    table_text = (root / TABLE).read_text(encoding="ascii")
    rows = frozenset(aarch64_rows(table_text))
    registers = register_pattern(
        register_stems(table_text, (root / FRAME).read_text(encoding="ascii")))
    files = kernel_tree(root, "*.tkb")
    checked = 0
    failures: list[str] = []
    for path in files:
        relative = path.relative_to(root).as_posix()
        if (relative.startswith(ALLOWED_TREES) or BARE_TEST_TREE.match(relative)):
            continue
        checked += 1
        failures.extend(violations(relative, path.read_text(encoding="ascii"),
                                   rows, registers))
    if failures:
        print("FAIL arch-system-instructions:")
        for failure in failures:
            print(f"  {failure}")
        print("Reach the CPU and the interrupt controller through the arch API in "
              "kernel/arch (GitHub issues #1551, #2693): add or use an inline "
              "wrapper there with an arch-neutral name.")
        return 1
    report_pass("arch-system-instructions",
                f"{checked} arch-neutral kernel files name none of the "
                f"{len(rows)} AArch64 instruction rows, no EL register and no "
                "interrupt controller name",
                files=checked, rows=len(rows))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
