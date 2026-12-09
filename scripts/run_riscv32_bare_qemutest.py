#!/usr/bin/env python3
"""Bare-metal Takibi on riscv32 (GitHub issue #1553, RISC-V #50).

run_riscv32_bare_qemutest.py qemu [--controls] <takibi> <build-dir>
    Compile kernel/tests/riscv32_bare/virt.tkb (which uses hello.tkb) for
    riscv32 with +a, assemble start.S, link with link.ld, boot the image
    on QEMU virt riscv32 (-M virt -bios none), and require exactly the
    expected UART transcript and a clean exit (the SiFive test finisher's
    pass command) within the timeout. The guest takes one vCPU through
    scripts/qemu.sh under the host-wide lease (#719).

run_riscv32_bare_qemutest.py soc [--controls] <takibi> <build-dir>
    The same line from soc_i9.tkb on the takibi-hardware SoC pinned in
    hardware.lock, in its Verilator simulation (soc-i9-sim's main.exe, run
    in a subshell with the hardware toolchain's environment, never on this
    repository's PATH). The image carries a RISC-V Image header for the
    SoC's boot ROM. The simulator stops at --until or after --max cycles;
    it must report "[sim] OK" and print the line.

--controls first runs the passing case, then plants a wrong expected line
and a start that never reaches main (a hung program), and on QEMU a start
that prints the right line but exits with status 1; each must be refused
within its bound. Not the kernel: the arch split (#1561) is pending.
"""
import os
import subprocess
import sys
import time

from pass_line import report_pass
from qemu_vcpu_lease import QEMU, lease

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "kernel", "tests", "riscv32_bare")
TRIPLE = "riscv32-unknown-none-elf"
EXPECTED = b"takibi riscv32 hello\n"
WRONG = b"takibi riscv32 hellO\n"
QEMU_TIMEOUT = 10.0
QEMU_HANG_TIMEOUT = 3.0
# soc_i9 cycles: the boot ROM's copy and the line at the simulated UART's
# baud rate. Measured 2026-12-09 (see docs/BUILD_CHECKS.md); the bound
# leaves headroom and is what a hung or wrong run costs.
SOC_MAX_CYCLES = 1000000
# The Verilator model is compiled on every run (minutes), then simulated.
SOC_TIMEOUT = 300.0
# A start that spins before main: the hung-program control.
HANG_START = """    .section .text.boot, "ax"
    .globl _start
_start:
    j _start
"""
# QEMU only: the exact expected line, then the finisher's fail command with
# code 1 -- a right transcript with a wrong exit status must be refused.
FAIL_EXIT_START = """    .section .text.boot, "ax"
    .globl _start
_start:
    li t0, 0x10000000
    la t1, line
1:  lbu t2, 0(t1)
    beqz t2, 2f
    sb t2, 0(t0)
    addi t1, t1, 1
    j 1b
2:  li t0, 0x100000
    li t1, 0x13333
    sw t1, 0(t0)
3:  j 3b
line:
    .asciz "takibi riscv32 hello\\n"
"""
PLATFORMS = {
    # name: (main source, start, linker script, flat binary?)
    "qemu": ("virt.tkb", "start.S", "link.ld", False),
    "soc": ("soc_i9.tkb", "start_soc_i9.S", "link_soc_i9.ld", True),
}


def run(cmd):
    proc = subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        raise SystemExit("FAIL riscv32-bare: exit %d: %s"
                         % (proc.returncode, " ".join(cmd)))


def build(takibi, platform, out, start_src=None):
    main_src, start, script, flat = PLATFORMS[platform]
    os.makedirs(out, exist_ok=True)
    obj = os.path.join(out, platform + ".o")
    # Root-relative sources: --check-unused-file names them as the
    # compiler's diagnostics do. The unused check covers this directory's
    # files, not the kernel library they use (boot_once.tkb).
    rel = "kernel/tests/riscv32_bare/"
    run([takibi, rel + main_src, "--target", TRIPLE,
         "--features", "+a", "--regions", "--external-entry", "main",
         "--check-unused-file", rel + main_src,
         "--check-unused-file", rel + "hello.tkb", "-o", obj])
    start = os.path.join(SRC, start)
    if start_src is not None:
        start = os.path.join(out, "planted_start.S")
        with open(start, "w") as f:
            f.write(start_src)
    start_o = os.path.join(out, platform + "_" + os.path.basename(start) + ".o")
    run(["llvm-mc-19", "--triple=" + TRIPLE, "--filetype=obj", start,
         "-o", start_o])
    stem = os.path.join(out, platform + ("_planted" if start_src else ""))
    run(["ld.lld-19", "-T", os.path.join(SRC, script), start_o, obj,
         "-o", stem + ".elf"])
    if not flat:
        return stem + ".elf"
    run(["llvm-objcopy-19", "-O", "binary", stem + ".elf", stem + ".bin"])
    return stem + ".bin"


def boot_qemu(image, expected, timeout):
    """Return (refusal or None, transcript, seconds)."""
    env = dict(os.environ, TAKIBI_QEMU_ARCH="riscv32")
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            [QEMU, "-M", "virt", "-bios", "none", "-nographic",
             "-monitor", "none", "-serial", "stdio", "-kernel", image],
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


def hardware_checkout():
    return subprocess.run([os.path.join(ROOT, "scripts", "fetch_hardware.sh")],
                          check=True, capture_output=True,
                          text=True).stdout.strip()


def boot_soc(image, expected, timeout):
    """Return (refusal or None, transcript, seconds)."""
    hw = hardware_checkout()
    sim = os.path.join(hw, "_build/default/designs/soc_i9/sim/main.exe")
    rom = os.path.join(hw, "_build/default/sw/linux/boot/boot.bin")
    dtb = os.path.join(hw, "build/linux/boot/soc.dtb")
    for need in (sim, rom, dtb):
        if not os.path.exists(need):
            return ("missing %s (run make hardware-linux-sim once)" % need,
                    b"", 0.0)
    until = expected.decode().rstrip("\n")
    # The hardware toolchain's environment only inside this subshell; the
    # takibi build's dune and opam variables must not reach it.
    script = ('unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL '
              'OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH '
              'OCAML_TOPLEVEL_PATH; cd "$1" && eval "$(scripts/toolchain.sh env)" '
              '&& cd "$2" && exec "$3" --verilator "$4" "$5" "$6" '
              '--until "$7" --max "$8"')
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            ["bash", "-c", script, "soc", hw, os.path.dirname(image), sim,
             rom, dtb, image, until, str(SOC_MAX_CYCLES)],
            stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as e:
        return ("simulator did not finish within %.0fs" % timeout,
                e.stdout or b"", time.monotonic() - t0)
    secs = time.monotonic() - t0
    # Verilator's build output also goes to stdout; the UART line is the
    # one the check needs.
    log = os.path.join(os.path.dirname(image),
                       os.path.basename(image) + ".sim.log")
    with open(log, "wb") as f:
        f.write(proc.stdout + b"\n--- stderr ---\n" + proc.stderr)
    if proc.returncode != 0 or b"[sim] OK" not in proc.stderr:
        tail = proc.stderr.decode(errors="replace").strip().splitlines()[-3:]
        return ("simulator exit %d: %s (log %s)"
                % (proc.returncode, " | ".join(tail), log), proc.stdout, secs)
    # The simulator stops as soon as --until has appeared, before the
    # newline, and the UART text comes last on stdout after the model
    # build's output: the line must be the whole last line.
    line = expected.rstrip(b"\n")
    if proc.stdout.rsplit(b"\n", 1)[-1] != line:
        return ("last UART line %r, expected %r (log %s)"
                % (proc.stdout.rsplit(b"\n", 1)[-1][-80:], line, log),
                proc.stdout, secs)
    return (None, line + b"\n", secs)


def main(argv):
    args = argv[1:]
    platform = args.pop(0) if args and args[0] in PLATFORMS else None
    controls = bool(args) and args[0] == "--controls"
    if controls:
        args.pop(0)
    if platform is None or len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    takibi, out = os.path.abspath(args[0]), os.path.abspath(args[1])
    if platform == "qemu":
        lease(1)
        boot, timeout, hang_timeout = boot_qemu, QEMU_TIMEOUT, QEMU_HANG_TIMEOUT
        lane = "riscv32-bare-qemu"
    else:
        boot, timeout, hang_timeout = boot_soc, SOC_TIMEOUT, SOC_TIMEOUT
        lane = "riscv32-bare-soc"
    image = build(takibi, platform, out)
    bad, text, secs = boot(image, EXPECTED, timeout)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (lane, bad), file=sys.stderr)
        return 1
    print("passed in %.2fs" % secs)
    if not controls:
        report_pass(lane, "%s printed the expected line and stopped cleanly "
                    "in %.2fs" % (platform, secs), boots=1)
        return 0
    hang = build(takibi, platform, os.path.join(out, "hang"), HANG_START)
    cases = [("wrong expected line", image, WRONG, timeout),
             ("hung program", hang, EXPECTED, hang_timeout)]
    if platform == "qemu":
        wrong_exit = build(takibi, platform, os.path.join(out, "fail-exit"),
                           FAIL_EXIT_START)
        cases.append(("right line with exit status 1", wrong_exit, EXPECTED,
                      timeout))
    for name, img, expected, bound in cases:
        bad, _, secs = boot(img, expected, bound)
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
                "expected line, a hung program and (QEMU) a wrong exit status are "
                "refused within their "
                "bounds", cases=len(cases) + 1)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
