#!/usr/bin/env python3
"""Planted controls for check_asm_irq_mask.py (GitHub issue #2737).

Each case plants text in one unlisted assembly file beside the real sources:
a mask change in any of the three architectures must be refused by its line,
and the same words in a comment, a string or a symbol, or a read of the mask,
must pass. The lists are controlled by dropping what they name.
"""

from __future__ import annotations

import sys

import check_asm_irq_mask as checker
from pass_line import CaseCount, report_pass

CASES = CaseCount()
PLANTED = "kernel/arch/arm64/kernel/planted.S"
USER_ENTRY = "kernel/arch/arm64/kernel/user_entry.S"
USER_ACCESS = "kernel/arch/riscv/kernel/user_access.S"

REFUSED = [
    "msr DAIFSet, #0xf",
    "    msr     daifclr, #2",
    "msr daif, x9",
    "msr ALLINT, #1",
    "msr icc_pmr_el1, x0",
    "msr S3_3_C4_C2_1, x0",
    ".macro M reg\n msr \\reg, x0",
    "eret",
    "cli",
    "1:  sti; hlt",
    "popfq",
    "iretq",
    "sysretq",
    "csrsi sstatus, 2",
    "csrci mstatus, 8",
    "csrw sie, zero",
    "csrrci t2, sstatus, 2",
    "csrrw x0, 0x300, t0",
    "mret",
    "sret",
    "#define MASK_ALL cli",
    "#define MASK_ALL \\\n    cli",
    "nop /* c */ ; cli",
    # A block comment opener inside a `#` comment opens nothing.
    "# see kernel/*.tkb\ncli\n/* x */",
    "nop # see kernel/*.tkb\ncli",
    '.asciz "/*"\ncli',
]

ACCEPTED = [
    "// cli\n/* msr daifset, #2\n eret */",
    "# cli",
    "nop   # sti here",
    '.asciz "cli"',
    "b .Lcli\ncli_helper:\n bl kernel_sti_count",
    "sti: nop",
    "mrs x0, daif",
    "msr elr_el1, x9",
    "csrr t0, sstatus",
    "csrs scause, t0",
    "pushfq\n wfi",
]


def judge(extra: dict, drop=(), **lists) -> list:
    CASES.note()
    planted = dict(REAL)
    for path in drop:
        del planted[path]
    planted.update(extra)
    return checker.problems(planted, **lists)


def main() -> int:
    failures = []

    def expect(name: str, found: list, text: str) -> None:
        if not any(text in problem for problem in found):
            failures.append(f"{name}: not refused with {text!r}: {found}")

    clean = judge({})
    if clean:
        failures.append(f"the real tree is refused: {clean}")
    for body in REFUSED:
        expect(repr(body), judge({PLANTED: body + "\n"}),
               f"{PLANTED}:")
    for body in ACCEPTED:
        found = judge({PLANTED: body + "\n"})
        if found:
            failures.append(f"legal {body!r} was refused: {found}")
    expect("unlisted .inc", judge({"kernel/x/planted.inc": "cli\n"}),
           "kernel/x/planted.inc:1:")
    expect("include of a listed file",
           judge({PLANTED: '.include "kernel/arch/arm64/kernel/exception_context.inc"\n'}),
           "includes the listed entry file")
    expect("include of an unread file",
           judge({PLANTED: '#include "mask.h"\n'}), "does not read")
    expect("unlisting an entry file",
           judge({}, entries={k: v for k, v in checker.ENTRY_FILES.items()
                              if k != USER_ENTRY}),
           f"{USER_ENTRY}:")
    expect("missing entry file", judge({}, drop=[USER_ENTRY]), "stale")
    expect("entry file without a mask", judge({USER_ENTRY: "nop\n"}), "stale")
    expect("mask beside a SUM write",
           judge({USER_ACCESS: REAL[USER_ACCESS] + "    csrci sstatus, 2\n"}),
           "csrci sstatus, 2")
    expect("one more SUM write",
           judge({USER_ACCESS: REAL[USER_ACCESS] + "    csrs sstatus, t0\n"}),
           "found 2")
    if failures:
        for failure in failures:
            print(f"ERROR\tasm-irq-mask controls: {failure}")
        print(f"FAIL asm-irq-mask controls: {len(failures)} problem(s)")
        return 1
    report_pass("asm-irq-mask controls",
                f"{len(REFUSED)} planted mask changes refused, {len(ACCEPTED)} "
                "legal texts accepted and the lists held to the tree",
                cases=CASES.ran)
    return 0


REAL = checker.sources(checker.CHECKOUT)

if __name__ == "__main__":
    sys.exit(main())
