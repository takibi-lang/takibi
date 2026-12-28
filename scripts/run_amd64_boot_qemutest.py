#!/usr/bin/env python3
"""Boot the AMD64 image under OVMF and judge how far it gets (GitHub #2671,
#2699).

    run_amd64_boot_qemutest.py <kernel.elf> <takibi.efi>

The image is EFI/BOOT/BOOTX64.EFI on a FAT disk that QEMU makes from a
directory, so the firmware starts it as it would from a removable medium.
The disk and the firmware's variables are read-only: nothing is kept from one
run to the next.

The first guest must print the lines of judge_boot, the last of them
"takibi amd64: halted", with the fault at the guard page of the boot stack.
Then, on the same guest, the page tables and control registers are read back
through the monitor, and an injected NMI must be reported from its stack.

Of the first guest the runner also judges the clock (judge_clock): 64 ticks
of the local APIC timer must be one second by the kernel's clock, by the TSC
and by this runner's monotonic clock. QEMU's TCG states no invariant TSC, so
the clock is the tick count. Under TCG the guest's PIT and APIC timer run on
QEMU's virtual clock, which follows the host's, and its TSC is the host's:
agreement judges the kernel's programming and arithmetic, not a machine's
clocks.

The second guest runs the image with one instruction replaced: the store to
the guard page becomes a load of the stack pointer with an address in that
page, so the next call overflows the stack. judge_boot must refuse that
serial output, and the guest must report a double fault from its own stack.

A guest that does not print its line within TIMEOUT_SECONDS, or that QEMU
ends (-no-reboot: a triple fault), fails the lane.
"""

from __future__ import annotations

import json
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from qemu_vcpu_lease import QEMU, lease
from qmp_wire import qmp_reply

FIRMWARE = Path("/usr/share/OVMF/OVMF_CODE_4M.fd")
VARIABLES = Path("/usr/share/OVMF/OVMF_VARS_4M.fd")
# For each line that is waited for. One boot took 3 s on 2026-12-28.
TIMEOUT_SECONDS = 60
# What a second report after "halted" would take to appear.
SETTLE_SECONDS = 0.5
PAGE = 0x1000
FIRST_LINE = "takibi amd64: entered"
LAST_LINE = "takibi amd64: halted"
TIMING_LINE = "takibi amd64: timing 64 ticks"
# What the boot prints before the trap report, as patterns.
BOOT_LINES = [re.compile(pattern) for pattern in (
    FIRST_LINE,
    "takibi amd64: GDT, TSS and IDT loaded",
    "takibi amd64: kernel page tables loaded",
    "takibi amd64: invariant TSC: no",
    r"takibi amd64: TSC (\d+) kHz, APIC timer (\d+) kHz, by the PIT",
    "takibi amd64: clock: timer ticks",
    TIMING_LINE,
    r"takibi amd64: (\d+) ticks, clock (\d+) ns, TSC (\d+) ns",
    "takibi amd64: writing to a guard page",
)]
TIMING_REPORT = BOOT_LINES[7]
TICK_NS = 15625000
# QEMU's local APIC timer counts at 1 GHz, divided by 16.
APIC_TIMER_KHZ = 62500
# The TSC and this runner's clock against the kernel's clock over 64 ticks:
# a lost tick makes the kernel's clock slow, never fast.
CLOCK_LOW = 0.95
CLOCK_HIGH = 1.25
# Where the kernel maps the local APIC's page.
LAPIC_ADDRESS = 0xFFFFFFFFFEE00000
REPORT = re.compile(r"takibi amd64: trap, vector (\d+) error ([0-9a-f]{16})"
                    r" rip ([0-9a-f]{16}) rsp ([0-9a-f]{16})"
                    r"(?: address ([0-9a-f]{16}))?")
GUARDS = ("amd64_boot_stack_guard", "amd64_nmi_stack_guard",
          "amd64_double_fault_stack_guard")


class LaneError(Exception):
    """The guest did not do what the lane asks."""


def symbols(elf: str) -> dict[str, int]:
    listing = subprocess.run(["llvm-nm-20", "--defined-only", elf], check=True,
                             capture_output=True, text=True).stdout
    return {name: int(value, 16)
            for value, _, name in (line.split() for line in
                                   listing.splitlines())}


def our_lines(serial: bytes) -> list[str]:
    """The lines from the kernel's first one on; the firmware's are dropped."""
    text = serial.decode("latin-1")
    start = text.find(FIRST_LINE)
    if start < 0:
        return []
    return [line for line in text[start:].split("\r\n") if line]


def report(line: str, vector: int, error: int, sym: dict[str, int],
           stack: tuple[int, int], address: int | None = None) -> str | None:
    """Why LINE is not that trap report, or None. STACK bounds the rsp."""
    match = REPORT.fullmatch(line)
    if not match:
        return f"no trap report: {line!r}"
    if (int(match[1]), int(match[2], 16)) != (vector, error):
        return f"not vector {vector} error {error}: {line!r}"
    if not sym["amd64_text_start"] <= int(match[3], 16) < sym["amd64_text_end"]:
        return f"rip outside the text: {line!r}"
    if not stack[0] <= int(match[4], 16) <= stack[1]:
        return f"rsp outside {stack[0]:#x}..{stack[1]:#x}: {line!r}"
    found = None if match[5] is None else int(match[5], 16)
    if found != address:
        return f"wrong fault address: {line!r}"
    return None


def stack_of(sym: dict[str, int], name: str) -> tuple[int, int]:
    return (sym[f"amd64_{name}_stack_guard"] + PAGE,
            sym[f"amd64_{name}_stack_top"])


def boot_printed(lines: list[str]) -> bool:
    """Whether LINES begin with the whole boot."""
    return len(lines) >= len(BOOT_LINES) and all(
        pattern.fullmatch(line) for pattern, line in zip(BOOT_LINES, lines))


def judge_boot(serial: bytes, sym: dict[str, int]) -> str | None:
    """Why the boot did not reach its end, or None."""
    lines = our_lines(serial)
    if len(lines) != len(BOOT_LINES) + 2 or not boot_printed(lines) \
            or lines[-1] != LAST_LINE:
        return f"the boot lines are {lines}"
    return report(lines[len(BOOT_LINES)], 14, 2, sym, stack_of(sym, "boot"),
                  sym["amd64_boot_stack_guard"])


def judge_clock(serial: bytes, host_seconds: float) -> str | None:
    """Why the kernel's clock does not agree with the TSC and with
    HOST_SECONDS, the time this runner saw between the two timing lines."""
    lines = our_lines(serial)
    rates = BOOT_LINES[4].fullmatch(lines[4])
    timed = TIMING_REPORT.fullmatch(lines[7])
    assert rates and timed, "judge_boot matched these lines"
    if not APIC_TIMER_KHZ * 0.95 <= int(rates[2]) <= APIC_TIMER_KHZ * 1.05:
        return f"the APIC timer is not {APIC_TIMER_KHZ} kHz: {lines[4]!r}"
    ticks, clock, tsc = (int(timed[n]) for n in (1, 2, 3))
    if not 64 <= ticks <= 68:
        return f"not 64 ticks: {lines[7]!r}"
    # A tick may arrive between the count and either read of the clock.
    if abs(clock - ticks * TICK_NS) > 2 * TICK_NS:
        return f"the clock is not the tick count: {lines[7]!r}"
    if not CLOCK_LOW * clock <= tsc <= CLOCK_HIGH * clock:
        return f"the TSC disagrees with the clock: {lines[7]!r}"
    if not CLOCK_LOW * clock <= host_seconds * 1e9 <= CLOCK_HIGH * clock:
        return (f"this runner saw {host_seconds:.3f} s where the clock says "
                f"{clock / 1e9:.3f} s")
    return None


def expected_pages(sym: dict[str, int]) -> dict[int, tuple[bool, bool]]:
    """(no-execute, writable) of every page the kernel's tables must map."""
    pages = {LAPIC_ADDRESS: (True, True)}
    guards = {sym[name] for name in GUARDS}
    for page in range(sym["amd64_text_start"], sym["amd64_image_end"], PAGE):
        if page in guards:
            continue
        if page < sym["amd64_text_end"]:
            pages[page] = (False, False)
        else:
            pages[page] = (True, page >= sym["amd64_rodata_end"])
    return pages


def check_tables(listing: str, sym: dict[str, int]) -> None:
    """`info tlb`: exactly the image's pages and the local APIC's, W^X, none
    for ring 3, and the APIC's uncached."""
    found = {}
    for line in listing.splitlines():
        match = re.match(r"([0-9a-f]{16}): [0-9a-f]{16} (\S{9})", line)
        if not match:
            raise LaneError(f"unknown `info tlb` line {line!r}")
        flags = match[2]
        if flags[7] == "U":
            raise LaneError(f"a page of ring 3: {line!r}")
        # PCD and PWT: PAT entry 3, uncached.
        if int(match[1], 16) == LAPIC_ADDRESS and flags[5:7] != "CT":
            raise LaneError(f"the local APIC's page is cached: {line!r}")
        found[int(match[1], 16)] = (flags[0] == "X", flags[8] == "W")
    expected = expected_pages(sym)
    differ = sorted(page for page in found.keys() | expected.keys()
                    if found.get(page) != expected.get(page))
    if differ:
        shown = ", ".join(f"{page:#x} is {found.get(page)} not "
                          f"{expected.get(page)}" for page in differ[:4])
        raise LaneError(f"{len(differ)} pages differ (no-execute, writable): "
                        f"{shown}")


def register(registers: str, name: str) -> int:
    match = re.search(rf"\b{name} ?=([0-9a-f]+)", registers)
    if not match:
        raise LaneError(f"`info registers` names no {name}")
    return int(match[1], 16)


def check_control_registers(registers: str) -> None:
    for name, bits in (("CR0", (16,)), ("CR4", (7, 20, 21)), ("EFER", (11,))):
        value = register(registers, name)
        for bit in bits:
            if not value >> bit & 1:
                raise LaneError(f"{name} is {value:#x}: bit {bit} is clear")


def check_handler_stack(registers: str, sym: dict[str, int],
                        name: str) -> None:
    low, top = stack_of(sym, name)
    rsp = register(registers, "RSP")
    if not low <= rsp < top:
        raise LaneError(f"the handler is not on the {name} stack: "
                        f"rsp {rsp:#x}")


class Guest:
    def __init__(self, work: Path, image: bytes, log: Path) -> None:
        boot = work / "disk" / "EFI" / "BOOT"
        boot.mkdir(parents=True)
        # When this runner first saw each line it is asked to time.
        self.seen: dict[str, float] = {}
        (boot / "BOOTX64.EFI").write_bytes(image)
        self.log = log
        log.unlink(missing_ok=True)
        monitor = str(work / "qmp")
        self.process = subprocess.Popen(
            [QEMU, "-machine", "q35", "-cpu", "qemu64,+smep,+smap",
             "-m", "256", "-display", "none", "-monitor", "none",
             "-nic", "none", "-no-reboot", "-serial", f"file:{log}",
             "-qmp", f"unix:{monitor},server,nowait",
             "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={FIRMWARE}",
             "-drive", f"if=pflash,format=raw,unit=1,readonly=on,file={VARIABLES}",
             "-drive", f"if=none,id=disk,format=raw,readonly=on,file=fat:{work}/disk",
             "-device", "virtio-blk-pci,drive=disk"],
            stdin=subprocess.DEVNULL,
            env={**os.environ, "TAKIBI_QEMU_ARCH": "x86_64"})
        self.monitor_path = monitor
        self.stream = None

    def serial(self) -> bytes:
        return self.log.read_bytes() if self.log.exists() else b""

    def await_reports(self, count: int) -> None:
        """Wait until the last line stands COUNT times."""
        deadline = time.monotonic() + TIMEOUT_SECONDS
        wanted = (LAST_LINE + "\r\n").encode()
        while True:
            serial = self.serial()
            now = time.monotonic()
            for name, mark in (("begin", TIMING_LINE + "\r\n"),
                               ("end", " ns, TSC ")):
                if name not in self.seen and mark.encode() in serial:
                    self.seen[name] = now
            if serial.count(wanted) >= count:
                break
            if self.process.poll() is not None:
                raise LaneError("QEMU ended before the last line: "
                                f"{our_lines(self.serial())}")
            if time.monotonic() > deadline:
                raise LaneError(f"no {LAST_LINE!r} in {TIMEOUT_SECONDS} s: "
                                f"{our_lines(self.serial())}")
            time.sleep(0.005)
        time.sleep(SETTLE_SECONDS)

    def command(self, name: str, **arguments: str) -> object:
        if self.stream is None:
            connection = socket.socket(socket.AF_UNIX)
            connection.settimeout(TIMEOUT_SECONDS)
            connection.connect(self.monitor_path)
            self.stream = connection.makefile("rwb")
            connection.close()
            self.stream.readline()
            self.command("qmp_capabilities")
        request = {"execute": name}
        if arguments:
            request["arguments"] = {key.replace("_", "-"): value
                                    for key, value in arguments.items()}
        self.stream.write(json.dumps(request).encode() + b"\n")
        self.stream.flush()
        reply = qmp_reply(self.stream)
        if "return" not in reply:
            raise LaneError(f"the monitor refused {name}: {reply}")
        return reply["return"]

    def monitor(self, line: str) -> str:
        return str(self.command("human-monitor-command", command_line=line))

    def stop(self) -> None:
        if self.stream is not None:
            self.stream.close()
        self.process.kill()
        self.process.wait()


def overflow_image(image: bytes, sym: dict[str, int]) -> bytes:
    """The image with `movb $0, guard(%rip)` turned into
    `leaq guard+8(%rip), %rsp`, both seven bytes. File offset is RVA."""
    base = sym["amd64_image_base"]
    guard = sym["amd64_boot_stack_guard"]
    stores = []
    for offset in range(sym["amd64_text_start"] - base,
                        sym["amd64_text_end"] - base - 6):
        if image[offset:offset + 2] == b"\xc6\x05" and image[offset + 6] == 0:
            displacement = struct.unpack_from("<i", image, offset + 2)[0]
            if base + offset + 7 + displacement == guard:
                stores.append((offset, displacement))
    if len(stores) != 1:
        raise LaneError(f"{len(stores)} stores to the guard page in the image; "
                        "the planted fault needs one")
    offset, displacement = stores[0]
    planted = bytearray(image)
    planted[offset:offset + 7] = (b"\x48\x8d\x25"
                                  + struct.pack("<i", displacement + 8))
    return bytes(planted)


def run_boot(work: Path, image: bytes, sym: dict[str, int],
             log: Path) -> None:
    guest = Guest(work, image, log)
    try:
        guest.await_reports(1)
        problem = judge_boot(guest.serial(), sym) or judge_clock(
            guest.serial(), guest.seen["end"] - guest.seen["begin"])
        if problem:
            raise LaneError(problem)
        print(f"amd64-boot-qemu: {our_lines(guest.serial())[4]}")
        print(f"amd64-boot-qemu: {our_lines(guest.serial())[7]}, runner "
              f"{guest.seen['end'] - guest.seen['begin']:.3f} s")
        check_control_registers(guest.monitor("info registers"))
        check_tables(guest.monitor("info tlb"), sym)
        guest.command("inject-nmi")
        guest.await_reports(2)
        lines = our_lines(guest.serial())
        problem = (report(lines[-2], 2, 0, sym, stack_of(sym, "boot"))
                   if len(lines) == len(BOOT_LINES) + 4
                   else f"after the NMI: {lines}")
        if problem:
            raise LaneError(problem)
        check_handler_stack(guest.monitor("info registers"), sym, "nmi")
    finally:
        guest.stop()


def run_overflow(work: Path, image: bytes, sym: dict[str, int],
                 log: Path) -> None:
    guest = Guest(work, overflow_image(image, sym), log)
    try:
        guest.await_reports(1)
        if judge_boot(guest.serial(), sym) is None:
            raise LaneError("the boot judge passed the planted stack overflow")
        guard = sym["amd64_boot_stack_guard"]
        lines = our_lines(guest.serial())
        problem = (report(lines[-2], 8, 0, sym, (guard, guard + PAGE - 1))
                   if len(lines) == len(BOOT_LINES) + 2
                   and boot_printed(lines)
                   else f"the planted boot printed {lines}")
        if problem:
            raise LaneError(problem)
        check_handler_stack(guest.monitor("info registers"), sym,
                            "double_fault")
    finally:
        guest.stop()


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: run_amd64_boot_qemutest.py <kernel.elf> <takibi.efi>",
              file=sys.stderr)
        return 2
    lease(1)
    missing = [str(path) for path in (FIRMWARE, VARIABLES)
               if not path.is_file()]
    if missing:
        print(f"FAIL amd64-boot-qemu: no {', '.join(missing)} (package ovmf)",
              file=sys.stderr)
        return 1
    sym = symbols(argv[1])
    image = Path(argv[2]).read_bytes()
    logs = Path(argv[2]).parent
    for name, run in (("boot", run_boot), ("overflow", run_overflow)):
        log = logs / f"qemu-{name}.serial.log"
        with tempfile.TemporaryDirectory(prefix="takibi-amd64-") as work:
            try:
                run(Path(work), image, sym, log)
            except (LaneError, OSError) as error:
                print(f"FAIL amd64-boot-qemu: {name} guest: {error} "
                      f"(serial log {log})", file=sys.stderr)
                return 1
    print("PASS amd64-boot-qemu: UEFI boot, timer ticks and the clock against "
          "the TSC and the host, deliberate fault, page tables and "
          "control registers, NMI, and a planted stack overflow reported as a "
          "double fault and refused as a boot")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
