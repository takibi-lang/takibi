#!/usr/bin/env python3
"""Bare-metal Takibi on riscv32 (GitHub issue #1553, RISC-V #50).

run_riscv32_bare_qemutest.py qemu|soc|soc-fb --compile-only <takibi> <build-dir>
    The takibi step alone (GitHub issue #1973): langcheck compiles every
    riscv32 root even when no riscv lane runs.

run_riscv32_bare_qemutest.py qemu [--controls] <takibi> <build-dir>
    Compile kernel/tests/riscv32_bare/virt.tkb (which uses hello.tkb and
    atomic_test.tkb, the AtomicWord operations, range_words_test.tkb, the
    word loops of slice_copy and zero_fill, #2517, mul_const_test.tkb, u64
    products by constants, #2155, fdt_high_test.tkb, addresses above 4 GiB
    in a device tree, #2201, and region_pool_test.tkb, a pool's generations in
    a word of their own, #2421) for riscv32 with +m,+a, assemble start.S, link with link.ld, boot the image
    on QEMU virt riscv32 (-M virt -bios none), and require exactly the
    expected UART transcript and a clean exit (the SiFive test finisher's
    pass command) within the timeout. The guest takes one vCPU through
    scripts/qemu.sh under the host-wide lease (#719). The console is a
    stdio mux, and stdin carries C-a b: one serial BREAK, which
    console_test.tkb's ns16550 check (GitHub issue #1934) must see first. A
    misaligned access ends the run (qemu_alignment.py, #2531).

run_riscv32_bare_qemutest.py soc [--controls] <takibi> <build-dir>
    The same lines from soc_i9.tkb, after console_test.tkb's SoC check
    (no BREAK part: that UART has no line-status source, #1942), on the takibi-hardware SoC pinned in
    hardware.lock, in its Verilator simulation (soc-i9-sim's main.exe, run
    in a subshell with the hardware toolchain's environment, never on this
    repository's PATH). The image carries a RISC-V Image header for the
    SoC's boot ROM. The simulator stops at --until or after --max cycles;
    it must report "[sim] OK" and print the line, and its lockstep line
    ("[sim] ... M instructions in lockstep") must show M > 0: every SoC
    lane compares the RTL against the reference ISS (#1689). The lane
    prints that line, which scripts/hardware_publish.sh requires.

run_riscv32_bare_qemutest.py soc-fb [--controls] <takibi> <build-dir>
    GitHub issue #1628: soc_i9_fb.tkb drives the framebuffer
    (kernel/drivers/video/fb.tkb) on the SoC simulated with --fb, and must
    print "fb WIDTHxHEIGHT sum CHECKSUM frames ok" with the checksum of the
    picture it drew (fb_sum below). --controls also refuses a wrong
    expected line, and a driver copy that expects another contract
    version must print its attach refusal ("fb: wrong id ...") instead.
    The nibble order itself is checked where it is defined, by
    takibi-hardware's scanout tests: a CPU read-back cannot see it.

--controls first runs the passing case, then plants a wrong expected line
a start that never reaches main (a hung program), and an atomic_test.tkb
copy with a wrong fetch-add amount, which must print its specific FAIL
line instead of PASS; and on QEMU a start
that prints the right line but exits with status 1, and a boot without
the BREAK, which must print console_test.tkb's BREAK FAIL line; each must
be refused within its bound. On the SoC, a soc_i9.tkb copy that turns
ETBEI on with the RX unmask must print the console probe's rx FAIL line
and be refused (#1950). Not the kernel: the arch split (#1561) is pending.
"""
import os
import re
import subprocess
import sys
import time

import qemu_alignment
from pass_line import report_pass
from qemu_vcpu_lease import QEMU, lease
from run_riscv32_kernel_qemutest import caller_rules

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "kernel", "tests", "riscv32_bare")
TRIPLE = "riscv32-unknown-none-elf"
ATOMIC_PASS = b"PASS atomic_word load store cas fetch-add\n"
ATOMIC_MUTANT_FAIL = b"FAIL atomic_word fetch-add: cell after add\n"
HELLO = b"takibi riscv32 hello\n"
EXPECTED = ATOMIC_PASS + HELLO
WRONG = ATOMIC_PASS + b"takibi riscv32 hellO\n"
# QEMU only (#1934): the ns16550 console check prints first.
CONSOLE_PASS = b"PASS ns16550 iir lsr break ier\n"
# QEMU only (#2517): the second line of every boot, range_words_test.tkb's.
RANGE_PASS = b"PASS range_words copy clear overlap u8 u16 u32\n"
# QEMU only (#2155): the third line, mul_const_test.tkb's.
MUL_PASS = b"PASS mul_const u64 by 2^32 - 2^k in both halves\n"
# QEMU only (#2201): the fourth line, fdt_high_test.tkb's.
FDT_PASS = b"PASS fdt above 4 GiB: ram device reservation seed\n"
# QEMU only (#2421): the fifth line, region_pool_test.tkb's.
POOL_PASS = b"PASS region_pool 39999 reuses, neighbours, held, addresses, last generation\n"
# The SoC's UART has no line-status source, so its check has no BREAK
# part (#1942); it prints first there too.
SOC_CONSOLE_PASS = b"PASS ns16550 iir ier thre\n"
CONSOLE_NO_BREAK = b"FAIL ns16550 break: no line-status interrupt\n"
# SoC only (#1950): a soc_i9.tkb copy that turns ETBEI on with the RX
# unmask, so THR-empty raises a source the probe must report.
SOC_UNMASK = "    irq_uart_rx_unmask();\n"
SOC_CONSOLE_MUTANT_FAIL = b"FAIL ns16550 rx: a source pending with no input\n"
# The stdio mux's escape: C-a b sends a BREAK to the serial frontend.
MUX_BREAK = b"\x01b"
ATOMIC_SRC = "atomic_test.tkb"
ATOMIC_ADD = "let ATOMIC_TEST_ADD: usize = 5;"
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
    .ascii "PASS ns16550 iir lsr break ier\\n"
    .ascii "PASS range_words copy clear overlap u8 u16 u32\\n"
    .ascii "PASS mul_const u64 by 2^32 - 2^k in both halves\\n"
    .ascii "PASS fdt above 4 GiB: ram device reservation seed\\n"
    .ascii "PASS region_pool 39999 reuses, neighbours, held, addresses, last generation\\n"
    .ascii "PASS atomic_word load store cas fetch-add\\n"
    .asciz "takibi riscv32 hello\\n"
"""
PLATFORMS = {
    # name: (main source, start, linker script, flat binary?)
    "qemu": ("virt.tkb", "start.S", "link.ld", False),
    "soc": ("soc_i9.tkb", "start_soc_i9.S", "link_soc_i9.ld", True),
    "soc-fb": ("soc_i9_fb.tkb", "start_soc_i9.S", "link_soc_i9.ld", True),
}
FB_SRC = os.path.join("kernel", "drivers", "video", "fb.tkb")
FB_ID_CHECK = "if (id != FB_ID) {"
# The drawing: line y in colour (y / 8) & 15, then (0,0) = 15, (1,0) = 1,
# (639,479) = 1; lines y % 32 == 0 and the last read back in raster order
# as sum = sum * 31 + pixel + 1.
FB_WIDTH, FB_HEIGHT = 640, 480
# Drawing and reading back every pixel through the bus, then two frames of
# 420000 cycles (the raster runs at the system clock's rate in the sim).
FB_MAX_CYCLES = 40000000
FB_TIMEOUT = 900.0


def fb_sum():
    special = {(0, 0): 15, (1, 0): 1, (FB_WIDTH - 1, FB_HEIGHT - 1): 1}
    total = 0
    for y in range(FB_HEIGHT):
        if y % 32 != 0 and y != FB_HEIGHT - 1:
            continue
        line = (y // 8) & 15
        for x in range(FB_WIDTH):
            total = (total * 31 + special.get((x, y), line) + 1) & 0xFFFFFFFF
    return total


def fb_line(total):
    return b"fb %dx%d sum %08x frames ok\n" % (FB_WIDTH, FB_HEIGHT, total)


def run(cmd):
    proc = subprocess.run(cmd, capture_output=True, text=True, cwd=ROOT)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout + proc.stderr)
        raise SystemExit("FAIL riscv32-bare: exit %d: %s"
                         % (proc.returncode, " ".join(cmd)))


def plant_atomic_mutant(platform, out):
    """Copies of the platform file and atomic_test.tkb, inside the
    checkout (use paths are checkout-relative), with fetch-add's amount
    changed; return the planted platform file."""
    main_src = PLATFORMS[platform][0]
    rel = os.path.relpath(out, ROOT)
    if rel.startswith(".."):
        raise SystemExit("FAIL riscv32-bare: build dir %s outside %s"
                         % (out, ROOT))
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(SRC, ATOMIC_SRC)) as f:
        atomic = f.read()
    if atomic.count(ATOMIC_ADD) != 1:
        raise SystemExit("FAIL riscv32-bare: %r not once in %s"
                         % (ATOMIC_ADD, ATOMIC_SRC))
    with open(os.path.join(out, ATOMIC_SRC), "w") as f:
        f.write(atomic.replace(ATOMIC_ADD, ATOMIC_ADD.replace("5", "6")))
    use = 'use "kernel/tests/riscv32_bare/%s";' % ATOMIC_SRC
    with open(os.path.join(SRC, main_src)) as f:
        main = f.read()
    if main.count(use) != 1:
        raise SystemExit("FAIL riscv32-bare: %r not once in %s"
                         % (use, main_src))
    planted = os.path.join(out, main_src)
    with open(planted, "w") as f:
        f.write(main.replace(use, 'use "%s/%s";' % (rel, ATOMIC_SRC)))
    return planted


def plant_soc_console_mutant(out):
    """A soc_i9.tkb copy whose console probe enables ETBEI with the RX
    unmask (#1950), with an unchanged atomic_test.tkb copy beside it;
    return the planted main file."""
    rel = os.path.relpath(out, ROOT)
    if rel.startswith(".."):
        raise SystemExit("FAIL riscv32-bare: build dir %s outside %s"
                         % (out, ROOT))
    os.makedirs(out, exist_ok=True)
    main_src = PLATFORMS["soc"][0]
    with open(os.path.join(SRC, ATOMIC_SRC)) as f:
        atomic = f.read()
    with open(os.path.join(out, ATOMIC_SRC), "w") as f:
        f.write(atomic)
    use = 'use "kernel/tests/riscv32_bare/%s";' % ATOMIC_SRC
    with open(os.path.join(SRC, main_src)) as f:
        main = f.read()
    for token in (use, SOC_UNMASK):
        if main.count(token) != 1:
            raise SystemExit("FAIL riscv32-bare: %r not once in %s"
                             % (token, main_src))
    main = main.replace(use, 'use "%s/%s";' % (rel, ATOMIC_SRC))
    main = main.replace(SOC_UNMASK,
                        SOC_UNMASK + "    uart_tx_irq_enable();\n")
    planted = os.path.join(out, main_src)
    with open(planted, "w") as f:
        f.write(main)
    return planted


def compile_main(takibi, platform, out, main_path=None):
    """The takibi step alone: the platform's main to an RV32 object."""
    main_src = PLATFORMS[platform][0]
    if main_path is None:
        main_path = os.path.join(SRC, main_src)
    os.makedirs(out, exist_ok=True)
    obj = os.path.join(out, platform + ".o")
    # The unused check covers this directory's files, not the kernel
    # library they use (boot_once.tkb). Absolute paths work since #1572.
    if platform == "soc-fb":
        planted = os.path.join(os.path.dirname(main_path), "fb.tkb")
        unused = [main_path, planted if os.path.exists(planted)
                  else os.path.join(ROOT, FB_SRC)]
    else:
        unused = [main_path, os.path.join(SRC, "hello.tkb"),
                  os.path.join(os.path.dirname(main_path), ATOMIC_SRC)]
        if platform == "qemu":
            # The SoC uses only console_test_tx (#1942).
            unused += [os.path.join(SRC, name) for name in
                       ("console_test.tkb", "range_words_test.tkb",
                        "mul_const_test.tkb", "fdt_high_test.tkb",
                        "region_pool_test.tkb")]
    run([takibi, main_path, "--target", TRIPLE,
         # The core is RV32IMA; the framebuffer driver and the QEMU image's
         # mul_const_test.tkb multiply
        "--features", "+a" if platform == "soc" else "+m,+a",
        "--regions", "--external-entry", "main"]
        + [a for u in unused for a in ("--check-unused-file", u)]
        + ["-o", obj, "--facts", obj + ".facts"] + caller_rules(main_path))
    return obj


def build(takibi, platform, out, start_src=None, main_path=None):
    _, start, script, flat = PLATFORMS[platform]
    obj = compile_main(takibi, platform, out, main_path)
    start = os.path.join(SRC, start)
    if start_src is not None:
        start = os.path.join(out, "planted_start.S")
        with open(start, "w") as f:
            f.write(start_src)
    start_o = os.path.join(out, platform + "_" + os.path.basename(start) + ".o")
    run(["llvm-mc-20", "--triple=" + TRIPLE, "--filetype=obj", start,
         "-o", start_o])
    stem = os.path.join(out, platform + ("_planted" if start_src else ""))
    run(["ld.lld-20", "-T", os.path.join(SRC, script), start_o, obj,
         "-o", stem + ".elf"])
    if not flat:
        return stem + ".elf"
    run(["llvm-objcopy-20", "-O", "binary", stem + ".elf", stem + ".bin"])
    return stem + ".bin"


def boot_qemu(image, expected, timeout, send_break=True):
    """Return (refusal or None, transcript, seconds)."""
    env = dict(os.environ, TAKIBI_QEMU_ARCH="riscv32")
    expected = CONSOLE_PASS + expected if send_break else expected
    first, rest = expected.split(b"\n", 1)
    expected = first + b"\n" + RANGE_PASS + MUL_PASS + FDT_PASS + POOL_PASS + rest
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            [QEMU, "-M", "virt", "-bios", "none", "-nographic",
             "-monitor", "none", "-chardev", "stdio,id=con,mux=on",
             "-serial", "chardev:con", "-kernel", image]
            + qemu_alignment.arguments(image),
            env=env, input=MUX_BREAK if send_break else b"",
            capture_output=True, timeout=timeout)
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


LOCKSTEP = re.compile(rb"^\[sim\] \d+ cycles .*?, (\d+) instructions in lockstep",
                      re.M)


def lockstep_line(stderr):
    """The simulator's lockstep line when it compared at least one
    instruction against the reference ISS, else None (#1689)."""
    m = LOCKSTEP.search(stderr)
    if m is None or int(m.group(1)) == 0:
        return None
    return m.group(0).decode(errors="replace")


# How boot_soc's refusals begin. A control names the one it is about: a hung
# or slow simulator must not count as the refusal of a wrong line (D3282).
WRONG_LINES = "last UART lines"
OUT_OF_CYCLES = "simulator exit"


def boot_soc(image, expected, timeout, fb=False, max_cycles=None,
             console=False, typed=None, stop=None, besides=None):
    """Return (refusal or None, transcript, seconds). console: soc_i9.tkb
    prints SOC_CONSOLE_PASS first (#1942); the riscv32 kernel lanes, which
    also call this, do not. typed: lines, each ending in \\r, that the
    simulator types one after each prompt "> " on the UART (#1628). stop: the
    line that ends the run, when it is not expected's last one: a control
    that prints another line ends at it, not at the timeout. besides: text
    that may stand among the expected lines, and is taken out first."""
    hw = hardware_checkout()
    sim = os.path.join(hw, "_build/default/designs/soc_i9/sim/main.exe")
    rom = os.path.join(hw, "_build/default/sw/linux/boot/boot.bin")
    dtb = os.path.join(hw, "build/linux/boot/soc.dtb")
    for need in (sim, rom, dtb):
        if not os.path.exists(need):
            return ("missing %s (run make hardware-linux-sim once)" % need,
                    b"", 0.0)
    if console:
        expected = SOC_CONSOLE_PASS + expected
    until = (stop or expected).decode().rstrip("\n").rsplit("\n", 1)[-1]
    # The hardware toolchain's environment only inside this subshell; the
    # takibi build's dune and opam variables must not reach it.
    script = ('unset DUNE_ROOT DUNE_INVOCATION_LOCK MAKEFLAGS MFLAGS MAKELEVEL '
              'OPAMSWITCH OPAMROOT OCAMLPATH CAML_LD_LIBRARY_PATH '
              'OCAML_TOPLEVEL_PATH; cd "$1" && eval "$(scripts/toolchain.sh env)" '
              '&& cd "$2" && exec "$3" --verilator "$4" "$5" "$6" '
              '--until "$7" --max "$8" "${@:9}"')
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            ["bash", "-c", script, "soc", hw, os.path.dirname(image), sim,
             rom, dtb, image, until,
             str(max_cycles or (FB_MAX_CYCLES if fb else SOC_MAX_CYCLES))]
            + (["--fb"] if fb else [])
            + (["--input", typed] if typed else []),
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
        return (OUT_OF_CYCLES + " %d: %s (log %s)"
                % (proc.returncode, " | ".join(tail), log), proc.stdout, secs)
    lockstep = lockstep_line(proc.stderr)
    if lockstep is None:
        return ("no lockstep comparison against the reference ISS (log %s)"
                % log, proc.stdout, secs)
    print(lockstep)
    # The simulator stops as soon as --until has appeared, before the
    # newline, and the UART text comes last on stdout after the model
    # build's output: the expected lines must be the whole last lines.
    want = expected.rstrip(b"\n").split(b"\n")
    got = (proc.stdout.replace(besides, b"") if besides else proc.stdout
           ).split(b"\n")[-len(want):]
    if got != want:
        return (WRONG_LINES + " %r, expected %r (log %s)"
                % ([g[-80:] for g in got], want, log), proc.stdout, secs)
    return (None, expected, secs)


def plant_fb_mutant(out):
    """soc_i9_fb.tkb and a copy of fb.tkb that expects the next contract
    version, inside the checkout; return the planted main file."""
    rel = os.path.relpath(out, ROOT)
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(ROOT, FB_SRC)) as f:
        driver = f.read()
    if driver.count(FB_ID_CHECK) != 1:
        raise SystemExit("FAIL riscv32-bare: %r not once in %s" % (FB_ID_CHECK, FB_SRC))
    with open(os.path.join(out, "fb.tkb"), "w") as f:
        f.write(driver.replace(FB_ID_CHECK, "if (id != FB_ID + 1) {"))
    use = 'use "%s";' % FB_SRC.replace(os.sep, "/")
    with open(os.path.join(SRC, "soc_i9_fb.tkb")) as f:
        main = f.read()
    if main.count(use) != 1:
        raise SystemExit("FAIL riscv32-bare: %r not once in soc_i9_fb.tkb" % use)
    planted = os.path.join(out, "soc_i9_fb.tkb")
    with open(planted, "w") as f:
        f.write(main.replace(use, 'use "%s/fb.tkb";' % rel))
    return planted


def main_fb(takibi, out, controls):
    lane = "riscv32-bare-soc-fb"
    boot = lambda img, want, stop=None: boot_soc(img, want, FB_TIMEOUT,
                                                 fb=True, stop=stop)
    expected = fb_line(fb_sum())
    image = build(takibi, "soc-fb", out)
    bad, text, secs = boot(image, expected)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (lane, bad), file=sys.stderr)
        return 1
    if not controls:
        report_pass(lane, "the framebuffer driver drew and read back its "
                    "picture and saw two frames in %.2fs" % secs, boots=1)
        return 0
    mutant_out = os.path.join(out, "id-mutant")
    mutant = build(takibi, "soc-fb", mutant_out,
                   main_path=plant_fb_mutant(mutant_out))
    refusal = b"fb: wrong id 54464201\n"
    bad, _, _ = boot(mutant, refusal)
    if bad:
        print("FAIL %s-controls: the id mutant did not print %r: %s"
              % (lane, refusal, bad), file=sys.stderr)
        return 1
    # Each run ends at the line the image prints, not at the cycle limit.
    for name, img, want, stop in [
            ("wrong expected line", image, fb_line(fb_sum() ^ 1), expected),
            ("driver expecting another version", mutant, expected, refusal)]:
        bad, _, secs = boot(img, want, stop)
        if bad is None or not bad.startswith(WRONG_LINES):
            print("FAIL %s-controls: %s: %s" % (lane, name, bad or "accepted"),
                  file=sys.stderr)
            return 1
        print("refused %s in %.2fs: %s" % (name, secs, bad))
    report_pass(lane + "-controls", "the passing run is accepted; a wrong "
                "expected line and a driver expecting another contract version are "
                "refused; that driver prints its attach refusal",
                cases=3)
    return 0


def main(argv):
    args = argv[1:]
    platform = args.pop(0) if args and args[0] in PLATFORMS else None
    # GitHub issue #1973: the takibi step alone, in langcheck; the QEMU
    # lane runs only on some riscvcheck tiers and the SoC lanes in no gate.
    if args and args[0] == "--compile-only" and platform and len(args) == 3:
        takibi, out = os.path.abspath(args[1]), os.path.abspath(args[2])
        compile_main(takibi, platform, out)
        print("PASS riscv32-bare-%s-compile: %s compiles for riscv32"
              % (platform, os.path.join("kernel", "tests", "riscv32_bare",
                                        PLATFORMS[platform][0])))
        return 0
    controls = bool(args) and args[0] == "--controls"
    if controls:
        args.pop(0)
    if platform is None or len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    takibi, out = os.path.abspath(args[0]), os.path.abspath(args[1])
    if controls and platform != "qemu":
        # #1689: a simulator log without a nonzero lockstep count is no
        # SoC lane evidence.
        for name, text in [
                ("no lockstep line", b"[sim] OK\n"),
                ("a lockstep count of 0",
                 b"[sim] 9 cycles (x), 0 instructions in lockstep, 0 interrupts\n"
                 b"[sim] OK\n")]:
            if lockstep_line(text) is not None:
                print("FAIL riscv32-bare-%s-controls: %s was accepted"
                      % (platform, name), file=sys.stderr)
                return 1
            print("refused %s" % name)
    if platform == "soc-fb":
        return main_fb(takibi, out, controls)
    if platform == "qemu":
        lease(1)
        boot, timeout, hang_timeout = boot_qemu, QEMU_TIMEOUT, QEMU_HANG_TIMEOUT
        lane = "riscv32-bare-qemu"
    else:
        boot = lambda img, want, bound: boot_soc(img, want, bound,
                                                 console=True)
        timeout, hang_timeout = SOC_TIMEOUT, SOC_TIMEOUT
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
    mutant_out = os.path.join(out, "atomic-mutant")
    mutant = build(takibi, platform, mutant_out,
                   main_path=plant_atomic_mutant(platform, mutant_out))
    bad, text, _ = boot(mutant, ATOMIC_MUTANT_FAIL + HELLO, timeout)
    if bad:
        print("FAIL %s-controls: the fetch-add mutant did not print %r: %s"
              % (lane, ATOMIC_MUTANT_FAIL, bad), file=sys.stderr)
        return 1
    print("mutant printed %r" % ATOMIC_MUTANT_FAIL.rstrip(b"\n"))
    if platform == "qemu":
        bad, text, _ = boot_qemu(image, CONSOLE_NO_BREAK + EXPECTED, timeout,
                                 send_break=False)
        if bad:
            print("FAIL %s-controls: a boot without the BREAK did not print "
                  "%r: %s" % (lane, CONSOLE_NO_BREAK, bad), file=sys.stderr)
            return 1
        print("no-BREAK boot printed %r" % CONSOLE_NO_BREAK.rstrip(b"\n"))
    else:
        console_out = os.path.join(out, "console-mutant")
        console_mutant = build(takibi, platform, console_out,
                               main_path=plant_soc_console_mutant(console_out))
        bad, text, _ = boot_soc(console_mutant,
                                SOC_CONSOLE_MUTANT_FAIL + EXPECTED, timeout)
        if bad:
            print("FAIL %s-controls: the ETBEI mutant did not print %r: %s"
                  % (lane, SOC_CONSOLE_MUTANT_FAIL, bad), file=sys.stderr)
            return 1
        print("ETBEI mutant printed %r"
              % SOC_CONSOLE_MUTANT_FAIL.rstrip(b"\n"))
    cases = [("wrong expected line", image, WRONG, timeout),
             ("hung program", hang, EXPECTED, hang_timeout),
             ("fetch-add mutant", mutant, EXPECTED, timeout)]
    if platform == "qemu":
        wrong_exit = build(takibi, platform, os.path.join(out, "fail-exit"),
                           FAIL_EXIT_START)
        cases.append(("right line with exit status 1", wrong_exit, EXPECTED,
                      timeout))
        cases.append(("a boot without the BREAK", image, EXPECTED, timeout))
    else:
        cases.append(("console probe ETBEI mutant", console_mutant, EXPECTED,
                      timeout))
    for name, img, expected, bound in cases:
        if name == "a boot without the BREAK":
            bad, _, secs = boot_qemu(img, CONSOLE_PASS + expected, bound,
                                     send_break=False)
        else:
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
    report_pass(lane + "-controls", "the passing run is accepted; a fetch-add "
                "mutant prints its FAIL line; a wrong "
                "expected line, a hung program, the mutant and (QEMU) a wrong exit status "
                "and a boot without the BREAK, and (SoC) the console probe's "
                "ETBEI mutant are "
                "refused within their "
                "bounds", cases=len(cases) + 1)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
