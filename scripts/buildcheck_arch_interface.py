#!/usr/bin/env python3
"""The architecture operations state what neutral code declares (#2209).

kernel/mm/address_space.tkb and kernel/kernel/process.tkb declare, without a
body, each operation of kernel/arch/@/mm that neutral code calls. The compiler
refuses an implementation that states anything else (lib/interface_decl.ml).
This runs that rule on the real files of both architectures: the tree as it is
gets past the rule, and each weakening of issue #2209, planted in one
architecture's own file, is refused with the diagnostic of the rule.

The rule runs before type checking, so ROOTS need not be a program that
compiles: "accepted" means that the compile reached the type-check phase, or
went past it. `make kernelbuild` compiles the arm64 kernel in full, and
buildcheck_riscv32_compile.py the riscv32 core.

Usage: buildcheck_arch_interface.py <takibi>
"""
import os
import subprocess
import sys
import tempfile

from buildcheck_riscv32_compile import arch_tree_without, compile_phase
from pass_line import report_pass

NEUTRAL = ["kernel/mm/address_space.tkb", "kernel/kernel/process.tkb"]
ARCHES = {
    # arch directory: (target flags, files beside NEUTRAL, planted file)
    "kernel/arch/arm64": (
        ["--target", "aarch64-none-elf"],
        ["kernel/platform/qemu/mmu_layout.tkb"],
        "kernel/arch/arm64/mm/mmu.tkb"),
    "kernel/arch/riscv": (
        ["--target", "riscv32-unknown-none-elf", "--features", "+m,+a"],
        ["kernel/platform/soc_i9/mmu_layout.tkb",
         "kernel/arch/riscv/mm/mmu_space.tkb"],
        "kernel/arch/riscv/mm/mmu_space.tkb"),
}
RULE = "does not state the interface declared at kernel/mm/address_space.tkb"
# (operation, text of its signature, replacement, the diagnostic's end)
WEAKENINGS = [
    ("mmu_pte_clear", " !{changes_witness_CowMappingLoan}", "",
     "it does not state the effect 'changes_witness_CowMappingLoan'"),
    ("mmu_user_leaf_install", "requires init(", None,
     "its 'requires' and 'ensures' clauses differ"),
    ("mmu_pte_update", "permit: sink ", "permit: borrow ",
     "the type, mode or index of parameter 'permit' differs"),
]


# Both neutral files reach kernel/lib/boot_once.tkb, which declares its stop
# without a body. No file compiled here implements it, and the rule would
# report that before anything else.
BOOT_ONCE_STOP = "fn boot_once_unwritten_stop() {}\n"


def compile_arch(takibi, arch, cwd=None):
    flags, extra, _ = ARCHES[arch]
    with tempfile.TemporaryDirectory(prefix="arch-interface-") as tmp:
        stop = os.path.join(tmp, "stop.tkb")
        with open(stop, "w") as f:
            f.write(BOOT_ONCE_STOP)
        proc = subprocess.run(
            [takibi] + extra + NEUTRAL + [stop] + flags
            + ["--arch-dir", arch, "--regions", "--internal-no-object",
               "--internal-report-phase", "--internal-allow-unused"],
            capture_output=True, text=True, cwd=cwd)
    return proc.returncode, proc.stdout + "\n" + proc.stderr


def weaken(text, operation, old, new):
    """Edit one signature: OLD becomes NEW, or its whole line goes if None."""
    start = text.index("fn %s(" % operation)
    end = text.index("{\n", text.index(old, start))
    head = text[start:end]
    if new is None:
        line = next(l for l in head.splitlines() if old in l)
        head = head.replace(line, "")
    else:
        head = head.replace(old, new, 1)
    return text[:start] + head + text[end:]


def main():
    takibi = os.path.abspath(sys.argv[1])
    cases = 0
    failures = []
    for arch, (_, _, planted) in ARCHES.items():
        status, out = compile_arch(takibi, arch)
        phase, why = compile_phase(out)
        if RULE in out or phase in (None, "parse", "lower"):
            failures.append("%s: stops at phase %s, want type-check or later"
                            "\n%s" % (arch, phase or why, out.strip()[:2000]))
        cases += 1
        with open(planted) as f:
            text = f.read()
        for operation, old, new, reason in WEAKENINGS:
            with tempfile.TemporaryDirectory(prefix="arch-interface-") as tmp:
                arch_tree_without(tmp, planted)
                with open(os.path.join(tmp, planted), "w") as f:
                    f.write(weaken(text, operation, old, new))
                status, out = compile_arch(takibi, arch, cwd=tmp)
            want = "'%s' %s" % (operation, RULE)
            if (status == 0 or planted not in out or want not in out
                    or reason not in out):
                failures.append("%s without %r in %s: exit %d, want %r ... %r"
                                "\n%s" % (planted, old, operation, status,
                                          want, reason, out.strip()[:2000]))
            cases += 1
    for failure in failures:
        print("FAIL arch-interface: " + failure, file=sys.stderr)
    if failures:
        return 1
    report_pass("arch-interface",
                "both architectures state the declared mm operations, and "
                "each planted weakening is refused", cases=cases)
    return 0


if __name__ == "__main__":
    sys.exit(main())
