#!/usr/bin/env python3
"""Every kernel ELF walks to a complete recorded closure (GitHub issue #1963).

After `make kernelbuild-check`, each kernel ELF must have `<elf>.inputs`, and
every object or ELF its closure reaches must have `.inputs` or a compiler
`.facts/deps.d` (scripts/kernel_elf_sources.py --complete). A gap is an
output whose recipe does not run Makefile's `record_inputs`, or one built
before the record existed; scripts/kernel_elf_freshness.sh would refuse
every lane on that kernel. Timestamps are not checked here: that is the
freshness guard's job at lane time.

Usage: buildcheck_kernel_elf_closure.py <repo-root> [<elf>...]
With no ELF, checks kernel/build/{qemu,rpi5,amd64}/kernel*.elf, and refuses
a directory of these with none.
"""

import glob
import os
import subprocess
import sys

from pass_line import report_pass

HERE = os.path.dirname(os.path.abspath(__file__))


def main(argv):
    root = os.path.abspath(argv[1])
    elfs = argv[2:]
    if not elfs:
        for d in ("kernel/build/qemu", "kernel/build/rpi5", "kernel/build/amd64"):
            found = sorted(os.path.relpath(p, root) for p in
                           glob.glob(os.path.join(root, d, "kernel*.elf")))
            if not found:
                print(f"FAIL kernel-elf-closure: no kernel ELF in {d}",
                      file=sys.stderr)
                return 1
            elfs += found
    bad = []
    for elf in elfs:
        proc = subprocess.run(
            [sys.executable, os.path.join(HERE, "kernel_elf_sources.py"),
             "--complete", root, os.path.join(root, elf)],
            capture_output=True, text=True, check=False)
        if proc.returncode == 2:
            bad.append(f"{elf}: no {elf}.inputs")
        elif proc.returncode == 3:
            bad.append(f"{elf}: reaches {proc.stdout.strip()}, which has neither .inputs nor .facts/deps.d")
        elif proc.returncode != 0:
            bad.append(f"{elf}: walker failed ({proc.returncode}): {proc.stderr.strip()}")
    for line in bad:
        print(f"FAIL kernel-elf-closure: {line}", file=sys.stderr)
    if bad:
        print("  a recipe that makes a kernel/build object or ELF must run $(record_inputs) (Makefile);"
              " an output that predates it is rebuilt by mk/kernel_records.mk, so rerun"
              " `make kernelbuild-check`; a leftover with no rule left can be deleted", file=sys.stderr)
        return 1
    report_pass("kernel-elf-closure", "kernel ELFs walk to complete recorded closures",
                elfs=len(elfs))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
