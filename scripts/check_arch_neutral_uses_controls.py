#!/usr/bin/env python3
"""Planted controls for check_arch_neutral_uses.py (GitHub issue #1561).

Each case builds a temporary root holding one clean neutral file that uses
kernel/arch/@, plants one more file, and runs the check on that root: a
`use` naming a specific kernel/arch tree must be refused outside kernel/arch,
and the same path inside kernel/arch, in a kernel/tests/<arch>_bare program,
in a comment, or through `@` must pass. A Makefile LINUX_USER_EXTRA_SRCS
that links a specific kernel/arch file into a host test must be refused
(#1971); one that names arch-neutral files must pass.
"""

from __future__ import annotations

import contextlib
import io
import tempfile
from pathlib import Path

from pass_line import CaseCount, report_pass
import check_arch_neutral_uses as checker

CASES = CaseCount()

REFUSED = [
    # (planted file, body, the use the refusal must name)
    ("kernel/kernel/planted.tkb", 'use "kernel/arch/arm64/kernel/timer.tkb";\nfn f() {}\n',
     'use "kernel/arch/arm64/kernel/timer.tkb"'),
    ("kernel/platform/qemu/planted.tkb", 'use "kernel/arch/arm64/kernel/gicv2.tkb";\n',
     'use "kernel/arch/arm64/kernel/gicv2.tkb"'),
    ("linux_user/planted/planted.tkb",
     'use "kernel/arch/@/kernel/a.tkb";\nuse "kernel/arch/riscv/kernel/b.tkb";\n',
     'use "kernel/arch/riscv/kernel/b.tkb"'),
    # Only <arch>_bare directly under kernel/tests is exempt.
    ("kernel/tests/qemu/riscv32_bare/planted.tkb", 'use "kernel/arch/arm64/x.tkb";\n',
     'use "kernel/arch/arm64/x.tkb"'),
]

ACCEPTED = [
    ("kernel/arch/arm64/kernel/planted.tkb", 'use "kernel/arch/arm64/boot/cpu.tkb";\n'),
    ("kernel/tests/riscv32_bare/planted.tkb", 'use "kernel/arch/riscv32/x.tkb";\n'),
    ("kernel/kernel/planted.tkb", '// use "kernel/arch/arm64/kernel/timer.tkb";\nfn f() {}\n'),
    ("kernel/mm/planted.tkb", 'use "kernel/arch/@/mm/asid.tkb";\nuse "kernel/lib/x.tkb";\n'),
]

MAKEFILE_REFUSED = [
    ("$(LINUX_USER_DIR)/x/x_exe.o: LINUX_USER_EXTRA_SRCS := kernel/lib/a.tkb "
     "kernel/arch/riscv/boot/fdt_timebase.tkb\n",
     "LINUX_USER_EXTRA_SRCS kernel/arch/riscv/boot/fdt_timebase.tkb"),
    ("$(LINUX_USER_DIR)/y/y_exe.o: LINUX_USER_EXTRA_SRCS = kernel/arch/arm64/kernel/c.tkb\n",
     "LINUX_USER_EXTRA_SRCS kernel/arch/arm64/kernel/c.tkb"),
]

MAKEFILE_ACCEPTED = [
    "$(LINUX_USER_DIR)/x/x_exe.o: LINUX_USER_EXTRA_SRCS := kernel/boot/fdt.tkb\n"
    "$(LINUX_USER_DIR)/x/x_exe.o: kernel/arch/riscv/boot/fdt_timebase.tkb\n"
    "$(LINUX_USER_DIR)/x/x_exe.o: ARCH_DIR_FLAGS := --arch-dir kernel/arch/riscv\n",
]


class Result:
    def __init__(self, returncode: int, stdout: str):
        self.returncode = returncode
        self.stdout = stdout


def run(relative: str, body: str, makefile: str | None = None) -> Result:
    CASES.note()
    with tempfile.TemporaryDirectory(prefix="takibi-arch-uses-") as directory:
        root = Path(directory)
        neutral = root / "kernel/neutral.tkb"
        neutral.parent.mkdir(parents=True)
        neutral.write_text('use "kernel/arch/@/kernel/timer.tkb";\n', encoding="ascii")
        (root / "linux_user").mkdir()
        planted = root / relative
        planted.parent.mkdir(parents=True, exist_ok=True)
        planted.write_text(body, encoding="ascii")
        if makefile is not None:
            (root / "Makefile").write_text(makefile, encoding="ascii")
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
            failures.append(f"legal use in {relative} was refused:\n{result.stdout}")
    for makefile, expected in MAKEFILE_REFUSED:
        result = run("kernel/mm/clean.tkb", "fn f() {}\n", makefile)
        if result.returncode == 0 or "Makefile:1:" not in result.stdout or expected not in result.stdout:
            failures.append(f"planted Makefile {expected!r} was not refused:\n{result.stdout}")
    for makefile in MAKEFILE_ACCEPTED:
        result = run("kernel/mm/clean.tkb", "fn f() {}\n", makefile)
        if result.returncode != 0:
            failures.append(f"legal Makefile was refused:\n{result.stdout}")
    if failures:
        print("FAIL arch-neutral-uses controls:")
        for failure in failures:
            print(f"  {failure}")
        return 1
    report_pass("arch-neutral-uses controls",
                f"{len(REFUSED) + len(MAKEFILE_REFUSED)} planted arch-specific uses "
                f"refused and {len(ACCEPTED) + len(MAKEFILE_ACCEPTED)} legal "
                "placements accepted",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
