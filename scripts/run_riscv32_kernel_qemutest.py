#!/usr/bin/env python3
"""The riscv32 kernel-shaped harness on QEMU virt (GitHub issue #1671, #50).

run_riscv32_kernel_qemutest.py [--controls] <takibi> <build-dir>
    Assemble the boot ROM (for now the TEMPORARY stand-in
    kernel/tests/riscv32_kernel/rom/, until takibi-hardware#37's ROM is
    pinned), compile kernel/tests/riscv32_kernel/boot.tkb for riscv32 with
    kernel/arch/riscv/boot/entry.S and link_qemu.ld, and boot both on
    QEMU virt as maintainer decision D58 sets it up: -machine
    virt,aclint=on, -cpu rv32,sstc=on, -m 8M, -smp 4, the ROM through
    -bios. The
    ROM mrets to the kernel in S-mode; entry.S checks S-mode before main and
    points stvec at the compiler-generated riscv_trap_entry
    (kernel/arch/riscv/kernel/trap.tkb). main reads the timer rate from the
    DTB, takes one breakpoint, one illegal instruction (probes.S) and one
    Sstc timer interrupt through it, releases harts 1-3 and passes one
    ACLINT SSWI IPI around the ring 0 -> 1 -> 2 -> 3 -> 0 (#1671 slice d),
    lets every hart take three ticks from its own Sstc timer (#1675),
    turns Sv32 on, and enters a user
    program in U-mode that writes one line and exits through ecall.
    Requires exactly the boot line, the traps PASS line, the ring PASS
    line, the timers PASS line, the user's line and the user PASS line, and a clean finisher exit
    within the timeout. Four vCPUs through scripts/qemu.sh under the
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
Two planted boot.tkb copies prove Sv32 enforcement: a user program whose
write ecall is replaced by a load from address 0 (a kernel-only mapping)
must print the load page fault line, and a user page mapped without U must
print the instruction page fault line; both stop cleanly. The ring has
three controls that must print their FAIL line and stop cleanly: a boot.tkb
whose released harts do not pass the IPI on (hart 0 waits 100 ms), QEMU
with aclint=off (no SSWI node in the DTB), and -smp 2 (not four harts).
A boot.tkb whose released harts never arm their own timer must print the
timers FAIL line (hart 0 waits 100 of its own ticks).

Every kernel image this script links with the real entry.S (the passing
one and the planted probes.S and boot.tkb copies) first passes
scripts/buildcheck_riscv32_asm_invariants.py (#1676): the sret return
interval and assembly's declared entries, checked on the disassembled
image. --controls also runs that check's own planted shapes.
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
# The Takibi symbols assembly may name (#1133, #1676): entry.S calls main
# (hart 0) and secondary_main (harts 1-3) and points stvec at the
# generated trap entry.
TRAP_ENTRY = "riscv_trap_entry"
ASM_ENTRIES = "main secondary_main " + TRAP_ENTRY
TRIPLE = "riscv32-unknown-none-elf"
BOOT = b"takibi riscv32 kernel: S-mode entry\n"
EXPECTED = (BOOT + b"PASS riscv32 traps: breakpoint illegal-instruction timer\n"
            + b"PASS riscv32 ipi: ring 0 1 2 3 0\n"
            + b"PASS riscv32 timers: every hart ticked on its own timer\n"
            + b"user: hello from U-mode\n" + b"PASS riscv32 user: write exit\n")
TRAPS_PASS = BOOT + b"PASS riscv32 traps: breakpoint illegal-instruction timer\n"
TRAPS_FAIL = BOOT + b"FAIL riscv32 traps: a trap was not seen exactly once\n"
RING_PASS = TRAPS_PASS + b"PASS riscv32 ipi: ring 0 1 2 3 0\n"
TIMERS_PASS = RING_PASS + b"PASS riscv32 timers: every hart ticked on its own timer\n"
TIMERS_FAIL = RING_PASS + b"FAIL riscv32 timers: a hart did not tick on its own timer\n"
LOAD_FAULT = TIMERS_PASS + b"FAIL riscv32 user: load page fault\n"
INSN_FAULT = TIMERS_PASS + b"FAIL riscv32 user: instruction page fault\n"
RING_BROKEN = TRAPS_PASS + b"FAIL riscv32 ipi: the ring did not come back in order\n"
RING_NO_SSWI = TRAPS_PASS + b"FAIL riscv32 ipi: no ACLINT SSWI in the DTB\n"
RING_TWO_HARTS = TRAPS_PASS + b"FAIL riscv32 ipi: the DTB does not describe 4 harts\n"
# boot.tkb plant: a released hart parks without passing the ring on.
RING_SEND = "    riscv_ipi_send(next);\n"
RING_DROP = "    // riscv_ipi_send(next);\n"
# boot.tkb plant (#1675): released harts never arm their own timer.
OWN_TICKS = "    own_ticks(hartid);\n"
NO_OWN_TICKS = "    // own_ticks(hartid);\n"
SMP = 4
MACHINE = "virt,aclint=on"
# boot.tkb plants: the write ecall becomes lw t0, 0(zero); the user code
# page loses its U bit.
USER_WRITE_ECALL = "    0x00000073, // ecall (write)\n"
USER_LOAD_ZERO = "    0x00002283, // lw t0, 0(zero)\n"
USER_MAPPING = "Sv32Mapping::UserCode;"
USER_MAPPING_NO_U = "Sv32Mapping::UserCodeWithoutU;"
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
    bnez a0, 1f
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
    # The image check's own PASS line (#1676) belongs in the lane log.
    for line in proc.stdout.splitlines():
        if line.startswith("PASS "):
            print(line)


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


def build_kernel(takibi, out, start_text=None, probes_text=None,
                 main_text=None):
    os.makedirs(out, exist_ok=True)
    obj = os.path.join(out, "boot.o")
    main = MAIN
    if main_text is not None:
        # Inside the checkout: use paths are checkout-relative.
        if os.path.relpath(out, ROOT).startswith(".."):
            raise SystemExit("FAIL riscv32-kernel-qemu: build dir %s outside %s"
                             % (out, ROOT))
        main = os.path.join(out, "planted_boot.tkb")
        with open(main, "w") as f:
            f.write(main_text)
    run([takibi, main, "--target", TRIPLE, "--features", "+m,+a", "--regions",
         "--arch-dir", "kernel/arch/riscv",
         "--external-entry", "main", "--external-entry", "secondary_main",
         "--check-unused-file", main, "-o", obj])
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
    # GitHub issue #1676: the sret path and assembly entries, on the image.
    # A planted entry.S (hung start, S-mode ecall) is meant not to enter
    # Takibi, so only the real entry.S is held to the declared entries.
    if start_text is None:
        run([sys.executable, os.path.join(ROOT, "scripts",
                                          "buildcheck_riscv32_asm_invariants.py"),
             elf, "--takibi-object", obj, "--asm-entries", ASM_ENTRIES,
             "--trap-entry", TRAP_ENTRY, start_o, probes_o])
    return elf


def boot(rom, kernel, expected, timeout, parks=False, machine=MACHINE,
         smp=SMP):
    """Return (refusal or None, transcript, seconds). With parks, the
    guest is expected to stop without the finisher: the run must time out
    with exactly `expected` on the UART."""
    env = dict(os.environ, TAKIBI_QEMU_ARCH="riscv32")
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            [QEMU, "-machine", machine, "-cpu", "rv32,sstc=on",
             "-m", "8M", "-smp", str(smp), "-bios", rom, "-kernel", kernel,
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
    lease(SMP)
    rom = build_rom(os.path.join(out, "rom"))
    kernel = build_kernel(takibi, os.path.join(out, "kernel"))
    bad, text, secs = boot(rom, kernel, EXPECTED, TIMEOUT)
    sys.stdout.write(text.decode(errors="replace"))
    if bad:
        print("FAIL %s: %s" % (lane, bad), file=sys.stderr)
        return 1
    print("passed in %.2fs" % secs)
    if not controls:
        report_pass(lane, "the boot ROM dropped to S-mode; a breakpoint, an "
                    "illegal instruction and a timer interrupt went through "
                    "the generated sret path; an ACLINT SSWI IPI went round "
                    "four harts; a user program ran under Sv32 "
                    "and exited in %.2fs" % secs, boots=1)
        return 0
    run([sys.executable, os.path.join(ROOT, "scripts",
                                      "buildcheck_riscv32_asm_invariants.py"),
         "--controls"])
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
    with open(MAIN) as f:
        main_text = f.read()
    for needle in (USER_WRITE_ECALL, USER_MAPPING, RING_SEND, OWN_TICKS):
        if main_text.count(needle) != 1:
            raise SystemExit("FAIL %s-controls: %r not once in %s"
                             % (lane, needle, MAIN))
    load_zero = build_kernel(takibi, os.path.join(out, "load-zero"),
                             main_text=main_text.replace(USER_WRITE_ECALL,
                                                         USER_LOAD_ZERO))
    no_u = build_kernel(takibi, os.path.join(out, "no-u"),
                        main_text=main_text.replace(USER_MAPPING,
                                                    USER_MAPPING_NO_U))
    ring_drop = build_kernel(takibi, os.path.join(out, "ring-drop"),
                             main_text=main_text.replace(RING_SEND, RING_DROP))
    no_ticks = build_kernel(takibi, os.path.join(out, "no-own-ticks"),
                            main_text=main_text.replace(OWN_TICKS,
                                                        NO_OWN_TICKS))
    for name, k, expected, machine, smp in [
            ("a hart that does not pass the ring on", ring_drop, RING_BROKEN,
             MACHINE, SMP),
            ("harts 1-3 that never arm their own timer", no_ticks,
             TIMERS_FAIL, MACHINE, SMP),
            ("no ACLINT SSWI (aclint=off)", kernel, RING_NO_SSWI,
             "virt", SMP),
            ("two harts (-smp 2)", kernel, RING_TWO_HARTS, MACHINE, 2)]:
        bad, _, secs = boot(rom, k, expected, TIMEOUT, machine=machine,
                            smp=smp)
        if bad:
            print("FAIL %s-controls: %s: %s" % (lane, name, bad),
                  file=sys.stderr)
            return 1
        print("%s in %.2fs" % (name, secs))
    for name, r, k, expected, bound, parks in [
            ("double breakpoint prints its FAIL line", rom, twice,
             TRAPS_FAIL, TIMEOUT, False),
            ("S-mode ecall reaches the ROM's M-mode stop", rom, ecall,
             M_STOP, HANG_TIMEOUT, True),
            # entry.S's own check parks it silently: no fault, no line.
            ("kernel entered in M-mode parks in entry.S", stay_m, kernel,
             b"", HANG_TIMEOUT, True),
            ("user load from a kernel page faults", rom, load_zero,
             LOAD_FAULT, TIMEOUT, False),
            ("user page without U faults on fetch", rom, no_u,
             INSN_FAULT, TIMEOUT, False)]:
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
                "the ROM's M-mode stop, a kernel entered in M-mode parks "
                "silently, and a user load from a kernel page and a user "
                "page without U fault, a hart that drops the IPI ring, "
                "harts that never arm their own timer, "
                "aclint=off and -smp 2 print their ring FAIL lines; a wrong "
                "expected line, a hung kernel "
                "start and the double breakpoint "
                "are refused within their bounds",
                cases=len(cases) + 10)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
