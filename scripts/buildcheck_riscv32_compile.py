#!/usr/bin/env python3
"""Compile-only riscv32 build of the kernel sources that compile alone today.

GitHub issue #1550, step 1 of the RISC-V port (#50). Each source below is
compiled by itself for riscv32-unknown-none-elf and must produce an ELF32
RISC-V relocatable object. The list is the arch-neutral kernel sources that
compile without an image root; it grows as #1552's 32-bit-clean issues land.
The full kernel image roots import kernel/arch/arm64 and do not compile for
riscv32 yet; that inventory is evidence for #1552, not part of this check.

Usage: buildcheck_riscv32_compile.py <takibi-compiler>
"""
import os
import subprocess
import sys
import tempfile

from pass_line import report_pass

TRIPLE = "riscv32-unknown-none-elf"
EM_RISCV = 243

SOURCES = [
    "kernel/lib/atomic_enum.tkb",
    "kernel/lib/atomic_word.tkb",
    "kernel/lib/diagnostic_event_ids.tkb",
    "kernel/lib/execution_model.tkb",
    "kernel/benchmarks/service_space/fd_layout.tkb",
    "kernel/tests/ext2/httpd_elf_shapes.tkb",
]


def elf32_riscv(path):
    with open(path, "rb") as f:
        head = f.read(20)
    if len(head) < 20 or head[:4] != b"\x7fELF":
        return "not an ELF file"
    if head[4] != 1:
        return "ELF class %d, expected ELFCLASS32" % head[4]
    machine = int.from_bytes(head[18:20], "little")
    if machine != EM_RISCV:
        return "e_machine %d, expected EM_RISCV (%d)" % (machine, EM_RISCV)
    return None


def main(argv):
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    takibi = argv[1]
    failures = []
    with tempfile.TemporaryDirectory(prefix="riscv32-compile-") as tmp:
        for i, src in enumerate(SOURCES):
            out = os.path.join(tmp, "%d.o" % i)
            proc = subprocess.run(
                [takibi, src, "--target", TRIPLE, "--regions", "-o", out],
                capture_output=True, text=True)
            if proc.returncode != 0:
                first = (proc.stderr or proc.stdout).strip().splitlines()
                failures.append("%s: exit %d: %s" % (
                    src, proc.returncode, first[0] if first else ""))
                continue
            bad = elf32_riscv(out)
            if bad:
                failures.append("%s: %s" % (src, bad))
    for line in failures:
        print("FAIL riscv32-compile: " + line, file=sys.stderr)
    if failures:
        return 1
    report_pass("riscv32-compile",
                "%d kernel source(s) compile for %s to ELF32 RISC-V objects"
                % (len(SOURCES), TRIPLE), sources=len(SOURCES))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
