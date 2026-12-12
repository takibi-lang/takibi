#!/usr/bin/env python3
"""The riscv32 kernel-shaped harness on QEMU virt (GitHub issue #1671, #50).

run_riscv32_kernel_qemutest.py [--controls] <takibi> <build-dir>
    Assemble the boot ROM (for now the TEMPORARY stand-in
    kernel/tests/riscv32_kernel/rom/, until takibi-hardware#37's ROM is
    pinned), compile kernel/tests/riscv32_kernel/boot.tkb for riscv32 with
    kernel/arch/riscv/boot/entry.S and link_qemu.ld, and boot both on
    QEMU virt as maintainer decision D58 sets it up: -machine
    virt,aclint=on, -cpu rv32,sstc=on, -m 8M, the ROM through -bios. The
    ROM mrets to the kernel in S-mode; entry.S checks S-mode before main and
    points stvec at the compiler-generated riscv_trap_entry
    (kernel/arch/riscv/kernel/trap.tkb). main takes one breakpoint, one
    illegal instruction (probes.S) and one Sstc timer interrupt through it.
    Requires exactly the boot line and the PASS line and a clean finisher
    exit within the timeout. One vCPU through scripts/qemu.sh under the
    host-wide lease (#719).

--controls first runs the passing case, then must refuse within its bound:
a wrong expected line, a kernel start that never reaches main (hung), and
a probes.S that breaks twice (main must print
its FAIL line, which is refused). Three runs must instead show a specific
transcript: the double breakpoint prints the FAIL line and stops cleanly;
a kernel whose first instruction is an S-mode ecall (never delegated)
reaches the ROM's M-mode stop, which prints exactly "!M00000009" and
parks until the timeout; and a ROM that jumps to the kernel without
leaving M-mode leaves it parked by entry.S's S-mode check, with no output.
"""
import os
import subprocess
import sys
import time

from pass_line import report_pass
from qemu_vcpu_lease import QEMU, lease

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HARNESS = os.path.join(ROOT, "kernel", "tests", "riscv32_kernel")
ARCH_BOOT = os.path.join(ROOT, "kernel", "arch", "riscv", "boot")
ROM_SRC = os.path.join(HARNESS, "rom", "qemu_virt_rom.S")
ROM_LD = os.path.join(HARNESS, "rom", "rom.ld")
MAIN = os.path.join(HARNESS, "boot.tkb")
PROBES = os.path.join(HARNESS, "probes.S")
TRIPLE = "riscv32-unknown-none-elf"
BOOT = b"takibi riscv32 kernel: S-mode entry\n"
EXPECTED = (BOOT + b"PASS riscv32 traps: breakpoint illegal-instruction timer\n"
            + b"user: hello from U-mode\nPASS riscv32 user: write exit\n")
TRAPS_FAIL = BOOT + b"FAIL riscv32 traps: a trap was not seen exactly once\n"
M_STOP = b"!M00000009\n"
# One byte changed, built at run time rather than spelled out.
WRONG = EXPECTED.replace(b"entry", b"entrY")
TIMEOUT = 10.0
HANG_TIMEOUT = 3.0
HANG_START = """    .section .text.boot, "ax"
    .globl _start
_start:
    j _start
"""
# A kernel whose first instruction is an ecall from S-mode: not delegated,
# so the ROM's M-mode stop must report mcause 9.
ECALL_START = """    .section .text.boot, "ax"
    .globl _start
_start:
    ecall
1:  j 1b
"""
# probes.S breaking twice: the trap counts must catch it.
PROBE_EBREAK = "    ebreak\n"
PROBE_TWICE = "    ebreak\n    ebreak\n"
# The stand-in ROM without its drop to S-mode: mret replaced by a plain
# jump to mepc, so the kernel starts in M-mode.
ROM_MRET = "    mret\n"
ROM_STAY_M = "    csrr  t0, mepc\n    jr    t0\n"


def run(cmd):
    proc = subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        raise SystemExit("FAIL riscv32-kernel-qemu: exit %d: %s"
                         % (proc.returncode, " ".join(cmd)))


def assemble(src, out):
    run(["llvm-mc-20", "--triple=" + TRIPLE, "--mattr=+m,+a", "--filetype=obj",
         src, "-o", out])


def build_rom(out, rom_text=None):
    os.makedirs(out, exist_ok=True)
    src = ROM_SRC
    if rom_text is not None:
        src = os.path.join(out, "planted_rom.S")
        with open(src, "w") as f:
            f.write(rom_text)
    obj = os.path.join(out, "rom.o")
    assemble(src, obj)
    elf = os.path.join(out, "rom.elf")
    run(["ld.lld-20", "-T", ROM_LD, obj, "-o", elf])
    return elf


def build_kernel(takibi, out, start_text=None, probes_text=None):
    os.makedirs(out, exist_ok=True)
    obj = os.path.join(out, "boot.o")
    run([takibi, MAIN, "--target", TRIPLE, "--features", "+m,+a", "--regions",
         "--arch-dir", "kernel/arch/riscv",
         "--external-entry", "main", "--check-unused-file", MAIN, "-o", obj])
    start = os.path.join(ARCH_BOOT, "entry.S")
    if start_text is not None:
        start = os.path.join(out, "planted_entry.S")
        with open(start, "w") as f:
            f.write(start_text)
    start_o = os.path.join(out, "entry.o")
    assemble(start, start_o)
    probes = PROBES
    if probes_text is not None:
        probes = os.path.join(out, "planted_probes.S")
        with open(probes, "w") as f:
            f.write(probes_text)
    probes_o = os.path.join(out, "probes.o")
    assemble(probes, probes_o)
    elf = os.path.join(out, "kernel.elf")
    run(["ld.lld-20", "-T", os.path.join(ARCH_BOOT, "link_qemu.ld"),
         start_o, probes_o, obj, "-o", elf])
    return elf


def boot(rom, kernel, expected, timeout, parks=False):
    """Return (refusal or None, transcript, seconds). With parks, the
    guest is expected to stop without the finisher: the run must time out
    with exactly `expected` on the UART."""
    env = dict(os.environ, TAKIBI_QEMU_ARCH="riscv32")
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            [QEMU, "-machine", "virt,aclint=on", "-cpu", "rv32,sstc=on",
             "-m", "8M", "-smp", "1", "-bios", rom, "-kernel", kernel,
             "-nographic", "-monitor", "none", "-serial", "stdio"],
            env=env, stdin=subprocess.DEVNULL, capture_output=True,
            timeout=timeout)
    except subprocess.TimeoutExpired as e:
        out = e.stdout or b""
        if parks and out == expected:
            return (None, out, time.monotonic() - t0)
        return ("no finisher exit within %.0fs (transcript %r)" % (timeout, out),
                out, time.monotonic() - t0)
    if parks:
        return ("exited, expected to park: %r" % proc.stdout,
                proc.stdout, time.monotonic() - t0)
    secs = time.monotonic() - t0
    if proc.returncode != 0:
        return ("qemu exit %d: %s" % (proc.returncode,
                                      proc.stderr.decode(errors="replace").strip()),
                proc.stdout, secs)
    if proc.stdout != expected:
        return ("transcript %r, expected %r" % (proc.stdout, expected),
                proc.stdout, secs)
    return (None, proc.stdout, secs)


def main(argv):
    args = argv[1:]
    controls = bool(args) and args[0] == "--controls"
    if controls:
        args.pop(0)
    if len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    takibi, out = os.path.abspath(args[0]), os.path.abspath(args[1])
    lane = "riscv32-kernel-qemu"
    lease(1)
    rom = build_rom(os.path.join(out, "rom"))
    kernel = build_kernel(takibi, os.path.join(out, "kernel"))
    bad, text, secs = boot(rom, kernel, EXPECTED, TIMEOUT)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (lane, bad), file=sys.stderr)
        return 1
    print("passed in %.2fs" % secs)
    if not controls:
        report_pass(lane, "the boot ROM dropped to S-mode and a breakpoint, an "
                    "illegal instruction and a timer interrupt went through "
                    "the generated sret path in %.2fs" % secs, boots=1)
        return 0
    with open(ROM_SRC) as f:
        rom_text = f.read()
    if rom_text.count(ROM_MRET) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, ROM_MRET, ROM_SRC))
    stay_m = build_rom(os.path.join(out, "rom-stay-m"),
                       rom_text.replace(ROM_MRET, ROM_STAY_M))
    hang = build_kernel(takibi, os.path.join(out, "hang"), HANG_START)
    ecall = build_kernel(takibi, os.path.join(out, "ecall"), ECALL_START)
    with open(PROBES) as f:
        probes_text = f.read()
    if probes_text.count(PROBE_EBREAK) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, PROBE_EBREAK, PROBES))
    twice = build_kernel(takibi, os.path.join(out, "twice"),
                         probes_text=probes_text.replace(PROBE_EBREAK,
                                                         PROBE_TWICE))
    for name, r, k, expected, bound, parks in [
            ("double breakpoint prints its FAIL line", rom, twice,
             TRAPS_FAIL, TIMEOUT, False),
            ("S-mode ecall reaches the ROM's M-mode stop", rom, ecall,
             M_STOP, HANG_TIMEOUT, True),
            # entry.S's own check parks it silently: no fault, no line.
            ("kernel entered in M-mode parks in entry.S", stay_m, kernel,
             b"", HANG_TIMEOUT, True)]:
        bad, _, secs = boot(r, k, expected, bound, parks)
        if bad:
            print("FAIL %s-controls: %s: %s" % (lane, name, bad),
                  file=sys.stderr)
            return 1
        print("%s in %.2fs" % (name, secs))
    cases = [("wrong expected line", rom, kernel, WRONG, TIMEOUT),
             ("hung kernel start", rom, hang, EXPECTED, HANG_TIMEOUT),
             ("double breakpoint", rom, twice, EXPECTED, TIMEOUT)]
    for name, r, k, expected, bound in cases:
        bad, _, secs = boot(r, k, expected, bound)
        if bad is None:
            print("FAIL %s-controls: %s was accepted" % (lane, name),
                  file=sys.stderr)
            return 1
        if secs > bound + 2.0:
            print("FAIL %s-controls: %s took %.1fs" % (lane, name, secs),
                  file=sys.stderr)
            return 1
        print("refused %s in %.2fs: %s" % (name, secs, bad))
    report_pass(lane + "-controls", "the passing run is accepted; a double "
                "breakpoint prints its FAIL line, an S-mode ecall prints "
                "the ROM's M-mode stop and a kernel entered in M-mode parks "
                "silently; a wrong expected line, a hung kernel "
                "start and the double breakpoint "
                "are refused within their bounds",
                cases=len(cases) + 4)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
