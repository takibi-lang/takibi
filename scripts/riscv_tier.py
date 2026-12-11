#!/usr/bin/env python3
"""Which RISC-V tier a diff requires (GitHub issue #1556).

Maintainer decision on #1556 (2026-12-09): an RTL change (hardware.lock moves
to another takibi-hardware commit) runs the full set -- Verilator RTL run,
FPGA board and QEMU; a Takibi compiler or software change runs only
riscv32 QEMU and the FPGA board. docs/RISCV_TIERS.md maps the change
classes to lanes, their measured cost and the lane cache and budget.

This script only prints the tier and its make targets; `make riscv-tier`
runs them. Neither is wired into an aggregate: placing the lanes is a
maintainer decision (#908, #1556).

(default) --base REV --head REV
    Classify `git diff --name-only BASE...HEAD` (defaults origin/main and
    HEAD) and print one line per class seen, then `tier: <none|software|full>`
    and the lanes that tier requires.

--paths PATH...
    Classify the given repository paths instead of a git diff.

--lanes TIER
    Print only the make targets of TIER, one per line (for make riscv-tier).

--controls
    Planted diffs with a known tier; each must classify to exactly it.

Unlisted paths classify as software, so a new directory errs toward running
QEMU rather than skipping it.
"""
import argparse
import fnmatch
import os
import re
import subprocess
import sys

from pass_line import CaseCount, report_pass

TIERS = ("none", "software", "full")

# (class, tier, patterns). First matching class wins for a path; order
# matters only where patterns overlap (the *.md rule is last so a Markdown
# file under kernel/tests/riscv32_bare/ still counts as riscv32 arch code).
CLASSES = (
    ("rtl", "full", (
        "hardware.lock",
        "scripts/fetch_hardware.sh",
        "scripts/hardware_linux_sim.sh",
    )),
    ("riscv32-arch", "software", (
        "kernel/arch/riscv/*",
        "kernel/tests/riscv32_bare/*",
        "kernel/tests/riscv32_kernel/*",
        "scripts/run_riscv32_bare_qemutest.py",
        "scripts/run_riscv32_kernel_qemutest.py",
        "scripts/qemu.sh",
        "scripts/buildcheck_riscv32_compile.py",
        "scripts/riscv32_ptr32_inventory.tsv",
    )),
    ("not-riscv", "none", (
        "kernel/arch/arm64/*",
        "kernel/models/*",
        "linux_user/*",
        "docs/*",
        "img/*",
        ".agents/*",
        ".github/*",
        "*.md",
    )),
    ("compiler", "software", (
        "lib/*",
        "bin/*",
        "dune-project",
        "takibi.opam",
    )),
    ("arch-neutral-kernel", "software", (
        "kernel/*",
    )),
)

LANES = {
    "none": [],
    "software": [
        "riscv32-bare-qemu",
        "riscv32-bare-qemu-controls",
        "riscv32-kernel-qemu",
        "riscv32-kernel-qemu-controls",
        "fpga-i9-kernel-smoke",
    ],
    # hardware-linux-sim first: it builds the Verilator model the soc lanes use.
    "full": [
        "riscv32-tools-check",
        "riscv32-bare-qemu",
        "riscv32-bare-qemu-controls",
        "riscv32-kernel-qemu",
        "riscv32-kernel-qemu-controls",
        "hardware-linux-sim",
        "riscv32-bare-soc",
        "riscv32-bare-soc-controls",
        "fpga-i9-kernel-smoke",
        "fpga-hw-ci",
    ],
}


def classify(path):
    for name, tier, patterns in CLASSES:
        if any(fnmatch.fnmatchcase(path, p) for p in patterns):
            return name, tier
    return "unlisted", "software"


def tier_of(paths):
    """Return (tier, {class: [paths]})."""
    seen, tier = {}, "none"
    for path in paths:
        name, t = classify(path)
        seen.setdefault(name, []).append(path)
        if TIERS.index(t) > TIERS.index(tier):
            tier = t
    return tier, seen


def report(paths):
    tier, seen = tier_of(paths)
    for name in sorted(seen):
        files = seen[name]
        print("%s: %d file(s), e.g. %s" % (name, len(files), files[0]))
    print("tier: %s" % tier)
    for lane in LANES[tier]:
        print("  run: %s" % lane)
    return 0


def controls():
    cases = CaseCount()

    def expect(name, paths, want):
        cases.note()
        got, _ = tier_of(paths)
        if got != want:
            print("FAIL riscv-tier control %s: tier %s, expected %s"
                  % (name, got, want), file=sys.stderr)
            sys.exit(1)

    expect("empty diff", [], "none")
    expect("docs only", ["docs/BUILD_CHECKS.md", "AGENTS.md"], "none")
    expect("arm64 arch only", ["kernel/arch/arm64/mmu.tkb"], "none")
    expect("linux_user only", ["linux_user/tests/foo.tkb"], "none")
    expect("lock bump", ["hardware.lock"], "full")
    expect("lock bump beside docs", ["docs/x.md", "hardware.lock"], "full")
    expect("compiler backend", ["lib/llvm_gen.ml"], "software")
    expect("arch-neutral kernel", ["kernel/mm/frame.tkb"], "software")
    expect("riscv32 arch code", ["kernel/arch/riscv/kernel/trap.tkb"], "software")
    expect("riscv32 bare test markdown",
           ["kernel/tests/riscv32_bare/NOTES.md"], "software")
    expect("unlisted path", ["newdir/thing.c"], "software")
    expect("software and lock", ["lib/llvm_gen.ml", "hardware.lock"], "full")
    # Every lane a tier names is a make target, so make riscv-tier cannot
    # silently drift from the Makefile.
    makefile = open(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                 "..", "Makefile")).read()
    for tier, lanes in sorted(LANES.items()):
        for lane in lanes:
            cases.note()
            if not re.search(r"^%s:" % re.escape(lane), makefile, re.M):
                print("FAIL riscv-tier control: %s lane %s is not a make "
                      "target" % (tier, lane), file=sys.stderr)
                sys.exit(1)
    if not set(LANES["software"]) <= set(LANES["full"]):
        print("FAIL riscv-tier control: software lanes not all in full",
              file=sys.stderr)
        sys.exit(1)
    report_pass("riscv-tier-controls",
                "planted diffs classify to their expected tiers",
                cases=cases.ran)
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--controls", action="store_true")
    ap.add_argument("--base", default="origin/main")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--paths", nargs="*")
    ap.add_argument("--lanes", choices=TIERS)
    args = ap.parse_args()
    if args.controls:
        return controls()
    if args.lanes:
        print("\n".join(LANES[args.lanes]))
        return 0
    if args.paths is not None:
        return report(args.paths)
    out = subprocess.run(
        ["git", "diff", "--name-only", "%s...%s" % (args.base, args.head)],
        check=True, capture_output=True, text=True).stdout
    return report([p for p in out.splitlines() if p])


if __name__ == "__main__":
    sys.exit(main())
