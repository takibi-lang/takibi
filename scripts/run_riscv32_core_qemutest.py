#!/usr/bin/env python3
"""The first riscv32 image that links the memory and process core, on QEMU
virt with 8 MiB and one hart (GitHub issue #1841 slice 26, #1844 slice 27).

run_riscv32_core_qemutest.py [--controls] <takibi> <build-dir>
    Compile buildcheck_riscv32_compile.py's CORE_SET with
    kernel/tests/riscv32_core/core_boot.tkb, link it at the RAM's start and
    boot it. The kernel fills the machine with processes until none can be
    had, once for lack of pages and once for lack of stack slots, resets the
    process table each time and compares the page, slot and record counts.
    Then the hart idles. Two bytes are sent to its UART, each a second after
    the kernel says that it waits; each must come through the PLIC and wake
    it, and it must have slept in between. Requires "core: boot thread
    ready", both PASS lines and no FAIL line before "core: end".

--controls also plants, in core_boot.tkb, a round that does not reset the
table, a slot count left low, an event at every idle pass so that the hart
never sleeps, and a UART receive interrupt left off. The first three must
print their FAIL line, and none may print the PASS line it breaks."""
import os
import select
import subprocess
import sys
import time

import buildcheck_riscv32_compile as compile_check
import run_riscv32_kernel_qemutest as harness
from pass_line import report_pass

ROOT = harness.ROOT
LANE = "riscv32-core-qemu"
CORE = "kernel/tests/riscv32_core/"
MAIN = CORE + "core_boot.tkb"
ENTRIES = ["main", "secondary_main", "kernel_invariant_evidence",
           "riscv_trap_exception", "riscv_trap_interrupt",
           "__udivdi3", "__umoddi3"] + [
    "kernel_idle_%s_reenter" % why
    for why in ("exit", "block", "yield", "tick", "boot")]
READY = b"core: boot thread ready"
PASS = b"PASS riscv32 core: stacks run out and come back"
PASS_KEY = b"PASS riscv32 core: a key wakes the sleeping hart"
# What the kernel prints when it is about to wait for a key.
WAITS = (b"core: idle\n", b"core: first key\n")
KEY_AFTER = 1.0
KEY_ANSWER = 10.0
FAIL = b"FAIL riscv32 core: "
END = b"core: end"
TIMEOUT = 60.0
PLANTS = [
    # name, what, the text to replace, its replacement, the FAIL line's
    # reason (None: the kernel cannot say), the PASS line that must be gone
    ("no-reset", "a table that is not reset",
     "    kernel_process_execution_reset();\n    let after_records",
     "    let after_records", b"the reset kept a stack slot", PASS),
    ("few-slots", "a slot count left low",
     "    stack_window_open(open);\n", "",
     b"the pages did not run out first", PASS),
    ("no-sleep", "an idle hart that never sleeps",
     "    core_passes = core_passes + 1;\n",
     "    core_passes = core_passes + 1;\n    interrupt_notify();\n",
     b"the idle hart did not sleep", PASS_KEY),
    ("deaf", "a UART receive interrupt left off",
     "    irq_uart_rx_unmask();\n", "", None, PASS_KEY),
]


def build(takibi, out, main_text=None):
    os.makedirs(out, exist_ok=True)
    main = MAIN
    if main_text is not None:
        main = os.path.relpath(os.path.join(out, "planted_core_boot.tkb"), ROOT)
        with open(os.path.join(ROOT, main), "w") as f:
            f.write(main_text)
    obj = os.path.join(out, "core.o")
    command = [takibi] + compile_check.CORE_SET + [
        CORE + "standin.tkb", "kernel/arch/riscv/lib/int64.tkb", main,
        "--target", harness.TRIPLE, "--arch-dir", compile_check.ARCH_DIR,
        "--features", "+m,+a", "--regions", "--check-unused-file", main,
        "-o", obj]
    for entry in ENTRIES:
        command += ["--external-entry", entry]
    harness.run(command)
    objects = []
    for source in (["kernel/arch/riscv/boot/entry.S"] + compile_check.ARCH_ASM
                   + ["kernel/arch/riscv/kernel/kernel_trap.S",
                      CORE + "core_probe.S"]):
        name = os.path.splitext(os.path.basename(source))[0] + ".o"
        objects.append(os.path.join(out, name))
        harness.assemble(os.path.join(ROOT, source), objects[-1])
    elf = os.path.join(out, "core.elf")
    harness.run(["ld.lld-20", "-T", os.path.join(ROOT, CORE, "link_core_qemu.ld")]
                + objects + [obj, "-o", elf])
    return elf


def boot(rom, elf):
    """The transcript up to END, or until the kernel is silent too long."""
    process = subprocess.Popen(
        [harness.QEMU, "-machine", harness.MACHINE, "-cpu", harness.CPU,
         "-m", "8M", "-smp", "1"] + harness.ICOUNT
        + ["-bios", rom, "-kernel", elf, "-nographic", "-monitor", "none",
           "-serial", "stdio"],
        env=dict(os.environ, TAKIBI_QEMU_ARCH="riscv32"),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT)
    text, start, sent, waits_since = b"", time.monotonic(), 0, None
    limit = start + TIMEOUT
    try:
        while END not in text and time.monotonic() < limit:
            ready, _, _ = select.select([process.stdout], [], [], 0.1)
            if ready:
                piece = os.read(process.stdout.fileno(), 4096)
                if not piece:
                    break
                text += piece
            if sent < len(WAITS) and WAITS[sent] in text.replace(b"\r", b""):
                now = time.monotonic()
                waits_since = waits_since or now
                if now - waits_since >= KEY_AFTER:
                    process.stdin.write(b"k")
                    process.stdin.flush()
                    sent, waits_since, limit = sent + 1, None, now + KEY_ANSWER
    finally:
        process.kill()
        process.wait()
    return text, time.monotonic() - start


def main(argv):
    controls = "--controls" in argv[1:]
    args = [a for a in argv[1:] if a != "--controls"]
    if len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    takibi, out = os.path.abspath(args[0]), os.path.abspath(args[1])
    # Every image first: the vCPU lease is for the boots alone.
    rom = harness.build_rom(os.path.join(out, "rom"))
    kernel = build(takibi, os.path.join(out, "kernel"))
    planted = []
    if controls:
        with open(os.path.join(ROOT, MAIN)) as f:
            source = f.read()
        for name, what, needle, plant, reason, broken in PLANTS:
            if source.count(needle) != 1:
                raise SystemExit("FAIL %s-controls: %r not once in %s"
                                 % (LANE, needle, MAIN))
            image = build(takibi, os.path.join(out, name),
                          source.replace(needle, plant))
            planted.append((what, reason, broken, image))
    harness.lease(1)
    text, seconds = boot(rom, kernel)
    sys.stdout.write(text.decode(errors="replace"))
    if FAIL in text or not all(
            line in text for line in (READY, PASS, PASS_KEY, END)):
        print("FAIL %s: a PASS line is missing or a FAIL line is there" % LANE,
              file=sys.stderr)
        return 1
    if not controls:
        report_pass(LANE, "the riscv32 core booted, ran out of pages and of "
                    "stack slots, got every stack back, slept and was "
                    "woken by two keys, in %.2fs"
                    % seconds, boots=1)
        return 0
    for what, reason, broken, image in planted:
        text, _ = boot(rom, image)
        # Every plant but the first two boots as far as the wait for a key.
        reached = READY if broken == PASS else WAITS[0].strip()
        if (reached not in text or broken in text
                or (reason is not None and FAIL + reason not in text)):
            print("FAIL %s-controls: %s was not refused: %r"
                  % (LANE, what, text[-1500:]), file=sys.stderr)
            return 1
        print("control: %s: refused" % what)
    report_pass(LANE + "-controls", "%d planted faults are refused"
                % len(PLANTS), boots=1 + len(PLANTS))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
