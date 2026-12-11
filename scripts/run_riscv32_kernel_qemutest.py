#!/usr/bin/env python3
"""The riscv32 kernel-shaped harness on QEMU virt (GitHub issue #1671, #50).

run_riscv32_kernel_qemutest.py [--controls] <takibi> <build-dir>
    Assemble the boot ROM (for now the TEMPORARY stand-in
    kernel/tests/riscv32_kernel/rom/, until takibi-hardware#37's ROM is
    pinned), compile kernel/tests/riscv32_kernel/boot.tkb for riscv32 with
    kernel/arch/riscv/boot/entry.S and link_qemu.ld, and boot both on
    QEMU virt as maintainer decision D58 sets it up: -machine
    virt,aclint=on, -cpu rv32,sstc=on, -m 8M, the ROM through -bios. The
    ROM mrets to the kernel in S-mode; entry.S checks S-mode before main.
    Requires exactly the expected UART line and a clean finisher exit
    within the timeout. One vCPU through scripts/qemu.sh under the
    host-wide lease (#719).

--controls first runs the passing case, then must refuse within its bound:
a wrong expected line, a kernel start that never reaches main (hung), and
a ROM that jumps to the kernel without leaving M-mode (entry.S's S-mode
check must park it).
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
TRIPLE = "riscv32-unknown-none-elf"
EXPECTED = b"takibi riscv32 kernel: S-mode entry\n"
# One byte changed, built at run time rather than spelled out.
WRONG = EXPECTED.replace(b"entry", b"entrY")
TIMEOUT = 10.0
HANG_TIMEOUT = 3.0
HANG_START = """    .section .text.boot, "ax"
    .globl _start
_start:
    j _start
"""
# The stand-in ROM without its drop to S-mode: mret replaced by a plain
# jump, so the kernel starts in M-mode.
ROM_MRET = "    mret\n"
ROM_STAY_M = "    jr    t0\n"


def run(cmd):
    proc = subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        raise SystemExit("FAIL riscv32-kernel-qemu: exit %d: %s"
                         % (proc.returncode, " ".join(cmd)))


def assemble(src, out):
    run(["llvm-mc-20", "--triple=" + TRIPLE, "--mattr=+a", "--filetype=obj",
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


def build_kernel(takibi, out, start_text=None):
    os.makedirs(out, exist_ok=True)
    obj = os.path.join(out, "boot.o")
    run([takibi, MAIN, "--target", TRIPLE, "--features", "+a", "--regions",
         "--external-entry", "main", "--check-unused-file", MAIN, "-o", obj])
    start = os.path.join(ARCH_BOOT, "entry.S")
    if start_text is not None:
        start = os.path.join(out, "planted_entry.S")
        with open(start, "w") as f:
            f.write(start_text)
    start_o = os.path.join(out, "entry.o")
    assemble(start, start_o)
    elf = os.path.join(out, "kernel.elf")
    run(["ld.lld-20", "-T", os.path.join(ARCH_BOOT, "link_qemu.ld"),
         start_o, obj, "-o", elf])
    return elf


def boot(rom, kernel, expected, timeout):
    """Return (refusal or None, transcript, seconds)."""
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
        return ("no finisher exit within %.0fs" % timeout,
                e.stdout or b"", time.monotonic() - t0)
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
        report_pass(lane, "the boot ROM dropped to S-mode and the kernel "
                    "printed its line in %.2fs" % secs, boots=1)
        return 0
    with open(ROM_SRC) as f:
        rom_text = f.read()
    if rom_text.count(ROM_MRET) != 1:
        raise SystemExit("FAIL %s-controls: %r not once in %s"
                         % (lane, ROM_MRET, ROM_SRC))
    stay_m = build_rom(os.path.join(out, "rom-stay-m"),
                       rom_text.replace(ROM_MRET, ROM_STAY_M))
    hang = build_kernel(takibi, os.path.join(out, "hang"), HANG_START)
    cases = [("wrong expected line", rom, kernel, WRONG, TIMEOUT),
             ("hung kernel start", rom, hang, EXPECTED, HANG_TIMEOUT),
             ("kernel entered in M-mode", stay_m, kernel, EXPECTED,
              HANG_TIMEOUT)]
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
    report_pass(lane + "-controls", "the passing run is accepted; a wrong "
                "expected line, a hung kernel start and a kernel entered in "
                "M-mode are refused within their bounds",
                cases=len(cases) + 1)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
