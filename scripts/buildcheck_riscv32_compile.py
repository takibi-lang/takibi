#!/usr/bin/env python3
"""Compile-only riscv32 checks of the kernel (GitHub issue #1550, RISC-V #50).

standalone <takibi>
    Each arch-neutral kernel source in SOURCES compiles alone for
    riscv32-unknown-none-elf to an ELF32 EM_RISCV object. The list grows as
    #1552's 32-bit-clean issues land.

kernel-ptr32 <inventory.tsv> -- <takibi command ...>
    The kernel image roots import kernel/arch/arm64 and do not compile for
    riscv32 yet, so the maintained aarch64 kernel compile is type-checked
    with --internal-check-pointer-bits 32 (decision D5, #1550). Its
    diagnostics must equal the pinned inventory, compared as (file, message)
    pairs so unrelated line shifts do not churn it. A new diagnostic fails
    (a 64-bit assumption was added); an inventory row the compiler no longer
    reports fails too, so a fix must shrink the inventory in the same change.

--controls
    Plant a new diagnostic and drop a pinned one; both must be refused.
"""
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter

from pass_line import CaseCount, report_pass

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

DIAG = re.compile(r'^File "([^"#]+)[^"]*", line \d+, character \d+: (.*)$')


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


def standalone(takibi):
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


def read_inventory(path):
    rows = Counter()
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            src, msg = line.split("\t", 1)
            rows[(src, msg)] += 1
    return rows


def parse_diagnostics(text):
    return Counter((m.group(1), m.group(2))
                   for m in map(DIAG.match, text.splitlines()) if m)


def compare(pinned, seen, exit_code):
    """Return the failure lines; empty when seen matches pinned."""
    out = []
    for (src, msg), n in sorted((seen - pinned).items()):
        out.append("new 32-bit diagnostic (x%d) %s: %s" % (n, src, msg))
    for (src, msg), n in sorted((pinned - seen).items()):
        out.append("pinned diagnostic no longer reported (x%d) %s: %s -- "
                   "remove it from the inventory" % (n, src, msg))
    if pinned and exit_code == 0:
        out.append("compile succeeded although the inventory is not empty")
    if not pinned and exit_code != 0:
        out.append("compile failed (exit %d) with no pinned diagnostic"
                   % exit_code)
    return out


def kernel_ptr32(inventory, cmd):
    pinned = read_inventory(inventory)
    with tempfile.TemporaryDirectory(prefix="riscv32-ptr32-") as tmp:
        proc = subprocess.run(
            cmd + ["--internal-check-pointer-bits", "32",
                   "-o", os.path.join(tmp, "main.o")],
            capture_output=True, text=True)
    output = proc.stdout + "\n" + proc.stderr
    seen = parse_diagnostics(output)
    failures = compare(pinned, seen, proc.returncode)
    for line in failures:
        print("FAIL riscv32-ptr32: " + line, file=sys.stderr)
    if failures:
        return 1
    report_pass("riscv32-ptr32",
                "the aarch64 kernel type-checked with 32-bit usize reports "
                "exactly the %d pinned diagnostic(s) in %s"
                % (sum(pinned.values()), inventory),
                compiler_output_lines=len(output.strip().splitlines()))
    return 0


def controls():
    cases = CaseCount()
    base = Counter({("kernel/kernel/pipe.tkb", "m1"): 1,
                    ("kernel/kernel/pipe.tkb", "m2"): 1})
    text = ('File "kernel/kernel/pipe.tkb", line 1, character 2: m1\n'
            'File "kernel/kernel/pipe.tkb", line 9, character 3: m2\n'
            'PASS other-policy: noise\n')

    def expect(name, pinned, out, code, refused):
        cases.note()
        got = bool(compare(pinned, parse_diagnostics(out), code))
        if got != refused:
            print("FAIL riscv32-ptr32 control %s: refused=%s, expected %s"
                  % (name, got, refused), file=sys.stderr)
            sys.exit(1)

    expect("match", base, text, 1, False)
    expect("line shift", base, text.replace("line 9", "line 12"), 1, False)
    expect("planted new", base,
           text + 'File "kernel/mm/page.tkb", line 4, character 1: m3\n',
           1, True)
    expect("dropped pinned", base, text.split("\n", 1)[1], 1, True)
    expect("compile passed", base, text, 0, True)
    expect("empty inventory clean", Counter(), "", 0, False)
    report_pass("riscv32-ptr32-controls",
                "planted, dropped and passing-compile inventories are refused",
                cases=cases.ran)
    return 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "--controls":
        return controls()
    if len(argv) == 3 and argv[1] == "standalone":
        return standalone(argv[2])
    if len(argv) >= 5 and argv[1] == "kernel-ptr32" and argv[3] == "--":
        return kernel_ptr32(argv[2], argv[4:])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
