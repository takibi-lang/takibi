#!/usr/bin/env python3
"""Planted controls for check_fdt_platform_only.py (GitHub issue #2692).

Each case builds a temporary root holding a small Device Tree reader, one
clean neutral file and one planted file, and runs the check on that root. A
neutral file that `use`s kernel/boot, or names one of the reader's
declarations, must be refused, and so must a string literal that names the
Device Tree, an arm64 exception level or PSCI; the same text on the platform
or architecture side or in a comment must pass, as
must a declaration's name in a string. A root without the reader must be
refused, since the check would otherwise refuse nothing.
"""

from __future__ import annotations

import contextlib
import io
import tempfile
from pathlib import Path

from pass_line import CaseCount, report_pass
import check_fdt_platform_only as checker

CASES = CaseCount()

READER = ("struct PhysicalMemoryRegion { base: usize; size: usize; }\n"
          "must_use variant FdtMemoryResult { Invalid; }\n"
          "private fn fdt_read(base: usize) -> usize { return base; }\n"
          "fn fdt_detect_memory(base: usize) -> usize { return base; }\n")

REFUSED = [
    # (planted file, body, what the refusal must name)
    ("kernel/mm/planted.tkb", 'use "kernel/boot/fdt.tkb";\n',
     'use "kernel/boot/fdt.tkb"'),
    ("kernel/init/planted.tkb", "fn f() { fdt_detect_memory(0); }\n",
     "fdt_detect_memory"),
    ("kernel/kernel/planted.tkb", "fn f(r: PhysicalMemoryRegion) {}\n",
     "PhysicalMemoryRegion"),
    ("kernel/net/planted.tkb", "fn f() -> FdtMemoryResult {}\n",
     "FdtMemoryResult"),
    ("kernel/lib/planted.tkb", "fn f() { fdt_read(0); }\n", "fdt_read"),
    ("kernel/init/literal.tkb",
     'fn f() { kernel_boot_log("memory: source=dtb\\n"); }\n', "source=dtb"),
    ("kernel/kernel/literal.tkb",
     'fn f() { let c: u8 = \'"\'; g(bs"no /chosen seed"); }\n', "/chosen"),
    ("kernel/net/literal.tkb",
     'fn f() { kernel_boot_log("the Device Tree\\n"); }\n', "Device Tree"),
    ("kernel/kernel/level.tkb",
     'fn f() { kernel_boot_log("preempted at EL1\\n"); }\n', "at EL1"),
    ("kernel/printk/level.tkb",
     'fn f() { kernel_boot_log("done\\nel0 fault: pid="); }\n', "el0 fault"),
    ("kernel/init/register.tkb",
     'fn f() { kernel_boot_log(" ctr_el0="); }\n', "ctr_el0"),
    ("kernel/init/firmware.tkb",
     'fn f() { g(bs"a core PSCI started"); }\n', "PSCI"),
    ("kernel/init/return.tkb",
     'fn f() { kernel_boot_log("resumed by eret\\n"); }\n', "eret"),
]

ACCEPTED = [
    ("kernel/platform/fdt_boot.tkb",
     'use "kernel/boot/fdt.tkb";\nfn f() { fdt_detect_memory(0); }\n'),
    ("kernel/arch/riscv/boot/planted.tkb",
     'use "kernel/boot/fdt.tkb";\nfn f() { fdt_read(0); }\n'),
    ("kernel/tests/qemu/planted.tkb", "fn f() { fdt_detect_memory(0); }\n"),
    ("kernel/mm/comment.tkb",
     '// use "kernel/boot/fdt.tkb"; fdt_detect_memory\nfn f() {}\n'),
    ("kernel/mm/literal.tkb",
     'fn f() { kernel_boot_log(bs"fdt_detect_memory\\n"); }\n'),
    ("kernel/mm/other.tkb", "fn f() { fdt_detect_memory_count(); }\n"),
    ("kernel/platform/wording.tkb",
     'fn f() { kernel_boot_log("psci: missing from boot DTB\\n"); }\n'),
    ("kernel/mm/remark.tkb",
     '// "the boot DTB" and /chosen\nfn f() { g("adtbx"); }\n'),
    ("kernel/arch/arm64/kernel/level.tkb",
     'fn f() { kernel_boot_log("psci+el1\\n"); }\n'),
    ("kernel/platform/level.tkb",
     'fn f() { kernel_boot_log("EL0 eret PSCI\\n"); }\n'),
    ("kernel/mm/level_remark.tkb",
     '// "EL0" by eret, PSCI\nfn f() { g("level0 model1 interet psciloop"); }\n'),
]


class Result:
    def __init__(self, returncode: int, stdout: str):
        self.returncode = returncode
        self.stdout = stdout


def run(relative: str, body: str, reader: str | None = READER) -> Result:
    CASES.note()
    with tempfile.TemporaryDirectory(prefix="takibi-fdt-platform-") as directory:
        root = Path(directory)
        neutral = root / "kernel/neutral.tkb"
        neutral.parent.mkdir(parents=True)
        neutral.write_text("fn clean() {}\n", encoding="ascii")
        if reader is not None:
            (root / "kernel/boot").mkdir()
            (root / checker.READER).write_text(reader, encoding="ascii")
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
        if (result.returncode == 0 or f"{relative}:" not in result.stdout
                or expected not in result.stdout):
            failures.append(f"planted {expected!r} in {relative} was not "
                            f"refused:\n{result.stdout}")
    for relative, body in ACCEPTED:
        result = run(relative, body)
        if result.returncode != 0:
            failures.append(f"legal text in {relative} was refused:\n"
                            f"{result.stdout}")
    result = run("kernel/mm/clean.tkb", "fn f() {}\n", reader=None)
    if result.returncode == 0 or checker.READER not in result.stdout:
        failures.append(f"a root without the reader passed:\n{result.stdout}")
    if failures:
        print("FAIL fdt-platform-only controls:")
        for failure in failures:
            print(f"  {failure}")
        return 1
    report_pass("fdt-platform-only controls",
                f"{len(REFUSED)} planted Device Tree uses and Device Tree or "
                "arm64 wordings and a missing reader "
                f"refused, {len(ACCEPTED)} legal placements accepted",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
