#!/usr/bin/env python3
"""Planted controls for check_arch_system_instructions.py (GitHub issue #1551).

Each case copies the instruction table and the frame layout into a temporary
root, plants one kernel file, and runs the check on that root: the planted
instruction or register name must be refused outside kernel/arch and
kernel/platform, and the same text inside them, in a comment, in a string, or
as an exception-level word must pass.
"""

from __future__ import annotations

import contextlib
import io
import shutil
import tempfile
from pathlib import Path

from pass_line import CaseCount, report_pass
import check_arch_system_instructions as checker

ROOT = Path(__file__).resolve().parents[1]
TABLE = "lib/instr_spec.ml"
FRAME = "kernel/arch/arm64/kernel/exception_frame.tkb"

CASES = CaseCount()

REFUSED = [
    # (planted file, body, text the refusal must name)
    ("kernel/net/planted.tkb", "fn f() { isb(); }\n", "AArch64 system instruction isb"),
    ("kernel/kernel/planted.tkb", "fn f() -> usize { return mrs_cntpct_el0(); }\n",
     "AArch64 system instruction mrs_cntpct_el0"),
    ("kernel/fs/planted.tkb", "fn f() { while (true) { wfi(); } }\n",
     "AArch64 system instruction wfi"),
    ("kernel/lib/planted.tkb", "fn f() -> usize { return svc5(0, 0, 0, 0, 0, 0); }\n",
     "AArch64 system instruction svc5"),
    ("kernel/kernel/planted.tkb", "fn f(x: usize) -> usize { return frame_elr_el1(x); }\n",
     "EL register name frame_elr_el1"),
    ("kernel/kernel/planted.tkb", "fn f(x: usize) { frame_sp_el0_set(x, 0); }\n",
     "EL register name frame_sp_el0_set"),
    ("kernel/init/planted.tkb", "const PROBE_SPSR_EL1H: usize = 0x3C5;\n",
     "EL register name PROBE_SPSR_EL1H"),
    ("kernel/tests/planted.tkb", "fn read_thing_el2() -> usize { return 0; }\n",
     "EL register name read_thing_el2"),
    # Only <arch>_bare directly under kernel/tests is exempt (#1553).
    ("kernel/tests/qemu/planted.tkb", "fn f() { wfi(); }\n", "AArch64 system instruction wfi"),
    ("kernel/tests/qemu/riscv32_bare/planted.tkb", "fn f() { wfi(); }\n",
     "AArch64 system instruction wfi"),
    # GitHub issue #2693: the interrupt controller's names.
    ("kernel/drivers/planted.tkb", "fn f() { gic_intid_enable(48); }\n",
     "interrupt controller name gic_intid_enable"),
    ("kernel/drivers/planted.tkb", "fn f(x: IrqLine) -> u32 { return irq_line_intid(x); }\n",
     "interrupt controller name irq_line_intid"),
    ("kernel/kernel/planted.tkb", "const FIXTURE_SGI: usize = 3;\n",
     "interrupt controller name FIXTURE_SGI"),
    ("kernel/kernel/planted.tkb", "fn f(x: FdtGicInterrupt) {}\n",
     "interrupt controller name FdtGicInterrupt"),
    ("kernel/kernel/planted.tkb", "fn f() { log(\" gic=0x\"); }\n",
     'interrupt controller name " gic=0x"'),
    ("kernel/tests/planted.tkb", "fn f() { gicd_enable(); }\n",
     "interrupt controller name gicd_enable"),
]

ACCEPTED = [
    ("kernel/arch/arm64/kernel/planted.tkb", "fn f() -> usize { isb(); return frame_elr_el1(0); }\n"),
    ("kernel/platform/qemu/planted.tkb", "fn f() { wfi(); }\n"),
    ("kernel/tests/riscv32_bare/planted.tkb", "fn f() { wfi(); }\n"),
    # Build output, where the bare runners plant mutant copies (#1628);
    # source_scan.kernel_tree leaves it out (#1686).
    ("kernel/build/riscv32_bare/soc-fb-controls/id-mutant/planted.tkb", "fn f() { wfi(); }\n"),
    ("kernel/net/planted.tkb", "// isb(); frame_elr_el1\nfn f() { log(\"spsr_el1 isb\"); }\n"),
    ("kernel/kernel/planted.tkb", "fn frame_ref_from_el0_entry() {}\nfn kernel_process_el1_probe() {}\n"),
    ("kernel/kernel/planted.tkb", "fn f() { counter_read_ordered(); memory_barrier_full(); }\n"),
    ("kernel/platform/qemu/planted.tkb", "fn f() { gic_intid_enable(48); }\n"),
    ("kernel/arch/arm64/kernel/planted.tkb", "fn f() { gic_intid_enable(48); }\n"),
    ("kernel/boot/fdt.tkb", "struct FdtGicInterrupt { intid: usize; }\n"),
    ("kernel/tests/qemu/dma/planted.tkb", "fn f() { qemu_gic_attach(); }\n"),
    # A GIC in a comment, and words that only contain the letters.
    ("kernel/kernel/planted.tkb", "// the GIC INTID\nfn magic_logical(spi_bus: usize) { log(\"magic\"); }\n"),
]


class Result:
    def __init__(self, returncode: int, stdout: str):
        self.returncode = returncode
        self.stdout = stdout


def run(relative: str, body: str) -> Result:
    CASES.note()
    with tempfile.TemporaryDirectory(prefix="takibi-arch-sysinsn-") as directory:
        root = Path(directory)
        for copied in (TABLE, FRAME):
            (root / copied).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / copied, root / copied)
        # One clean arch-neutral file, so a case planted inside kernel/arch
        # is judged rather than refused for examining nothing.
        (root / "kernel/neutral.tkb").write_text("fn g() {}\n", encoding="ascii")
        planted = root / relative
        planted.parent.mkdir(parents=True, exist_ok=True)
        planted.write_text(body, encoding="ascii")
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            try:
                code = checker.check(root)
            except SystemExit as stop:
                print(stop.code)
                code = 1
        return Result(code, output.getvalue())


def main() -> int:
    failures = []
    for relative, body, expected in REFUSED:
        result = run(relative, body)
        if result.returncode == 0 or f"{relative}:" not in result.stdout or expected not in result.stdout:
            failures.append(f"planted {expected!r} in {relative} was not refused:\n{result.stdout}")
    for relative, body in ACCEPTED:
        result = run(relative, body)
        if result.returncode != 0:
            failures.append(f"legal text in {relative} was refused:\n{result.stdout}")
    if failures:
        print("FAIL arch-system-instructions controls:")
        for failure in failures:
            print(f"  {failure}")
        return 1
    report_pass("arch-system-instructions controls",
                f"{len(REFUSED)} planted names refused and {len(ACCEPTED)} legal placements accepted",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
