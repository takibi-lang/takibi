#!/usr/bin/env python3
# qemu-tick-window: parallel its clock verdict compares 64 guest ticks and the TSC with this runner's clock, which -icount would cut apart; it is sensitive to host load (0.95 to 1.25) (#2699, #2672)
"""Boot the AMD64 image under OVMF and judge how far it gets (GitHub #2671,
#2699), what it reads of the firmware's data (#2796, #2672) and which PCI
functions it finds (#2701). The boot runs under a process root built from
the published kernel tables (#2803, #2840), and CR3 must name it.

    run_amd64_boot_qemutest.py <kernel.elf> <takibi.efi> <assembly object>...
        -- <compiler> ...

The image is EFI/BOOT/BOOTX64.EFI on a FAT disk that QEMU makes from a
directory, so the firmware starts it as it would from a removable medium.
The disk and the firmware's variables are read-only: nothing is kept from one
run to the next.

The first guest must print the lines of judge_boot, the last of them
"takibi amd64: halted", with the fault at the guard page of the boot stack.
Then, on the same guest, the page tables and control registers are read back
through the monitor, and an injected NMI must be reported from its stack. The
tables must hold the image, the local APIC's page and the direct map of the
RAM that the guest reported, and no writable page of them may reach a frame of
the image's text or read-only data (#2806); changed copies of the listing must
be refused. One more guest runs an image whose direct map is given nothing to
seal, and that check must refuse its tables.

Of the first guest the runner also judges the clock (judge_clock): 64 ticks
of the local APIC timer must be one second by the kernel's clock, by the TSC
and by this runner's monotonic clock. QEMU's TCG states no invariant TSC, so
the clock is the tick count. Under TCG the guest's PIT and APIC timer run on
QEMU's virtual clock, which follows the host's, and its TSC is the host's:
agreement judges the kernel's programming and arithmetic, not a machine's
clocks.

The firmware's data is judged by parse_firmware: the devices are those of
QEMU's q35, and the addresses, which are the firmware's to choose, are
followed in the guest's physical memory through the monitor
(check_firmware_memory). Changed copies of the report must be refused.

The first guest also checks interrupt_wait and interrupt_notify (GitHub
#2700, boot/event_check.tkb): judge_boot wants the PASS line of each case, and
a wait that loses the pending interrupt hangs until TIMEOUT_SECONDS. That each
case can fail is shown by one more guest for each plant of amd64_boot_plants
(#2809), built with the command after "--", the image's compile command by an
absolute path, and linked with the assembly objects of the unplanted image,
the entry first: the planted image's case prints FAIL, or the CPU stays halted
in it.

The second guest runs the image with one instruction replaced: the store to
the guard page becomes a load of the stack pointer with an address in that
page, so the next call overflows the stack. judge_boot must refuse that
serial output, and the guest must report a double fault from its own stack.

The third guest is started by QEMU with four CPUs, a command line, which the
kernel must report (the first guest's firmware gives none), and PCI_DEVICES:
a function behind a PCI Express root port, a device of two functions and a
64-bit BAR among them.

The PCI report of the first and third guests is judged by check_pci against
QEMU's own list of its functions and BARs (`query-pci`), which the kernel has
no part in. For each virtio function, configuration space and the MSI-X table
are read in the guest's physical memory: MSI-X is on, entry 0 holds the
message the kernel gave, and every entry is masked. Changed copies of the
report must be refused. The page tables of the device space are judged by
check_device_pages.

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
from dataclasses import dataclass, replace
from functools import partial
from pathlib import Path

import amd64_boot_plants
from qemu_vcpu_lease import QEMU, lease
from qmp_wire import qmp_reply

FIRMWARE = Path("/usr/share/OVMF/OVMF_CODE_4M.fd")
VARIABLES = Path("/usr/share/OVMF/OVMF_VARS_4M.fd")
# For each line that is waited for. One boot took 3 s on 2026-12-28.
TIMEOUT_SECONDS = 60
# What a second report after "halted" would take to appear.
SETTLE_SECONDS = 0.5
# After the last line before a planted hang. The case that follows it takes one
# tick (16 ms) when it does not hang.
HANG_SECONDS = 3
PAGE = 0x1000
FIRST_LINE = "takibi amd64: entered"
LAST_LINE = "takibi amd64: halted"
TIMING_LINE = "takibi amd64: timing 64 ticks"
TABLES_LINE = "takibi amd64: kernel page tables loaded"
ROOT_LINE = "takibi amd64: running under a process root"
TSC_LINE = "takibi amd64: invariant TSC: no"
# What the boot prints before the trap report, as patterns.
BOOT_LINES = [re.compile(pattern) for pattern in (
    FIRST_LINE,
    "takibi amd64: GDT, TSS and IDT loaded",
    TABLES_LINE,
    ROOT_LINE,
    TSC_LINE,
    r"takibi amd64: TSC (\d+) kHz, APIC timer (\d+) kHz, by the PIT",
    "takibi amd64: clock: timer ticks",
    TIMING_LINE,
    r"takibi amd64: (\d+) ticks, clock (\d+) ns, TSC (\d+) ns",
    # The event wait (#2700), one line for each case of boot/event_check.tkb.
    *(f"takibi amd64: PASS event wait: {case}"
      for case in amd64_boot_plants.CASES),
    "takibi amd64: writing to a guard page",
)]
EVENT_LINE = "takibi amd64: PASS event wait: "
TIMING_REPORT = BOOT_LINES[8]
TICK_NS = 15625000
# QEMU's local APIC timer counts at 1 GHz, divided by 16.
APIC_TIMER_KHZ = 62500
# The TSC and this runner's clock against the kernel's clock over 64 ticks:
# a lost tick makes the kernel's clock slow, never fast.
CLOCK_LOW = 0.95
CLOCK_HIGH = 1.25
# Where the kernel maps the local APIC's page.
LAPIC_ADDRESS = 0xFFFFFFFFFEE00000
# Where the kernel maps device registers (mm/device_space.tkb).
DEVICE_SPACE = 0xFFFFFFFF40000000
DEVICE_SPACE_BYTES = 0x40000000
# The direct map of RAM and the room for it (mm/phys_map.tkb).
DIRECT_MAP = 0xFFFF888000000000
DIRECT_MAP_BYTES = 0x408000000000
LARGE_PAGE = 0x200000
# Where OVMF puts q35's configuration window, 1 MiB for each of 256 buses.
ECAM = 0xE0000000
ECAM_BYTES = 256 << 20
# The message of the kernel's MSI-X entry 0: vector 0x40 on APIC 0, masked.
MSIX_ENTRY_0 = (0xFEE00000, 0, 0x40, 1)
# The vendor of virtio functions. ivshmem has it too, and virtio-balloon has
# no MSI-X, so the functions that are to have it are read from the guest.
VIRTIO_VENDOR = 0x1AF4
PCI_DEVICES = [
    "-drive", "if=none,id=d0,driver=null-co,size=64M",
    "-device", "virtio-blk-pci,drive=d0",
    "-netdev", "hubport,hubid=0,id=n0",
    "-device", "virtio-net-pci,netdev=n0",
    "-device", "pcie-root-port,id=rp1,chassis=1,slot=1",
    "-netdev", "hubport,hubid=1,id=n1",
    "-device", "virtio-net-pci,netdev=n1,bus=rp1",
    "-device", "virtio-balloon-pci,addr=05.0,multifunction=on",
    "-device", "virtio-rng-pci,addr=05.1",
    "-object", "memory-backend-ram,id=shm,size=8M",
    "-device", "ivshmem-plain,memdev=shm",
]
PCI_NAME = r"takibi amd64: pci 0000:([0-9a-f]{2}):([0-9a-f]{2})\.([0-7]): "
PCI_FUNCTION = re.compile(PCI_NAME + r"\[([0-9a-f]{4}):([0-9a-f]{4})\] type "
                          r"(0[012]) class 0x([0-9a-f]{6})")
PCI_BAR = re.compile(PCI_NAME + r"BAR ([0-5]) \[(mem|io ) 0x([0-9a-f]+)-"
                     r"0x([0-9a-f]+)( 64bit)?( pref)?\]")
PCI_MSIX = re.compile(PCI_NAME + r"MSI-X entries 0x([0-9a-f]+), entry 0 set "
                      r"and masked")
PCI_TOTAL = re.compile(r"takibi amd64: pci functions 0x([0-9a-f]+) of "
                       r"0x([0-9a-f]+), complete")
MEMORY_MIB = 256
# What the firmware keeps of the guest's memory is less than this.
FIRMWARE_MIB = 32
COMMAND_LINE_CPUS = 4
# Longer than two of the pieces that the image prints it in (64 characters).
COMMAND_LINE = ("takibi.test=1 console=ttyS0,115200 takibi.pieces="
                "0123456789abcdefghijklmnopqrstuvwxyz"
                "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
HEX = "([0-9a-f]{16})"
MEMORY_LINE = re.compile(f"takibi amd64: memory {HEX} bytes {HEX}")
REGIONS_LINE = re.compile(r"takibi amd64: memory regions (\d+) of (\d+), bytes "
                          r"(\d+), other descriptors \d+")
IMAGE_LINE = re.compile(f"takibi amd64: image {HEX} bytes {HEX} reserved")
RSDP_LINE = re.compile(f"takibi amd64: acpi rsdp at {HEX}")
TABLE_LINE = re.compile(f"takibi amd64: acpi (.{{4}}) at {HEX} (read|skipped)")
XSDT_LINE = re.compile(f"takibi amd64: walked the xsdt at {HEX}")
DSDT_LINE = re.compile(f"takibi amd64: dsdt at {HEX}")
TABLES_READ = ["APIC", "FACP", "HPET", "MCFG"]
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


def split_firmware(lines: list[str]) -> tuple[list[str], list[str]]:
    """LINES without the report of the firmware's data, and that report: it
    stands between the second and third of BOOT_LINES."""
    first = [pattern.pattern for pattern in BOOT_LINES[:3]]
    if lines[:2] != first[:2] or first[2] not in lines:
        return lines, []
    end = lines.index(first[2])
    return lines[:2] + lines[end:], lines[2:end]


def split_pci(lines: list[str]) -> tuple[list[str], list[str]]:
    """LINES without the report of the PCI functions, and that report: it
    stands between the process root's line and the TSC's."""
    if ROOT_LINE not in lines or TSC_LINE not in lines:
        return lines, []
    start, end = lines.index(ROOT_LINE) + 1, lines.index(TSC_LINE)
    return lines[:start] + lines[end:], lines[start:end]


def split_reports(serial: bytes) -> tuple[list[str], list[str], list[str]]:
    """The boot lines, the firmware's report and the PCI report."""
    lines, firmware = split_firmware(our_lines(serial))
    lines, pci = split_pci(lines)
    return lines, firmware, pci


@dataclass(frozen=True)
class Bar:
    number: int
    memory: bool
    address: int
    size: int
    wide: bool
    prefetchable: bool


@dataclass
class Function:
    vendor: int
    device: int
    header: int
    # Base class and subclass, as QEMU's list gives them.
    kind: int
    bars: list[Bar]
    msix: int | None = None


Functions = dict[tuple[int, int, int], Function]


def parse_pci(lines: list[str]) -> Functions:
    """The kernel's report of the PCI functions, or LaneError."""
    found: Functions = {}

    def at(match: re.Match[str]) -> tuple[int, int, int]:
        return (int(match[1], 16), int(match[2], 16), int(match[3], 16))

    def known(match: re.Match[str]) -> Function:
        if at(match) not in found or at(match) != next(reversed(found)):
            raise LaneError(f"a line of no function: {match[0]!r}")
        return found[at(match)]

    if not lines or not PCI_TOTAL.fullmatch(lines[-1]):
        raise LaneError(f"no complete PCI report: {lines[-1:]}")
    for line in lines[:-1]:
        if match := PCI_FUNCTION.fullmatch(line):
            if at(match) in found:
                raise LaneError(f"a function listed twice: {line!r}")
            found[at(match)] = Function(
                int(match[4], 16), int(match[5], 16), int(match[6]),
                int(match[7], 16) >> 8, [])
        elif match := PCI_BAR.fullmatch(line):
            first, last = int(match[6], 16), int(match[7], 16)
            known(match).bars.append(Bar(
                int(match[4]), match[5] == "mem", first, last - first + 1,
                bool(match[8]), bool(match[9])))
        elif match := PCI_MSIX.fullmatch(line):
            known(match).msix = int(match[4], 16)
        else:
            raise LaneError(f"unknown PCI line {line!r}")
    total = PCI_TOTAL.fullmatch(lines[-1])
    assert total
    if not int(total[1], 16) == int(total[2], 16) == len(found):
        raise LaneError(f"{len(found)} functions, but {lines[-1]!r}")
    return found


def qemu_functions(answer: object) -> Functions:
    """What `query-pci` lists, the expansion ROMs left out."""
    found: Functions = {}

    def walk(devices: list[dict]) -> None:
        for device in devices:
            bars = [Bar(region["bar"], region["type"] == "memory",
                        region["address"], region["size"],
                        region.get("mem_type_64", False),
                        region.get("prefetch", False))
                    for region in device["regions"]
                    if region["bar"] < 6 and region["address"] >= 0]
            bridge = device.get("pci_bridge")
            found[(device["bus"], device["slot"], device["function"])] = \
                Function(device["id"]["vendor"], device["id"]["device"],
                         0 if bridge is None else 1,
                         device["class_info"]["class"],
                         sorted(bars, key=lambda bar: bar.number))
            if bridge:
                walk(bridge.get("devices", []))

    for bus in answer:  # type: ignore[attr-defined]
        walk(bus["devices"])
    return found


def judge_pci(found: Functions, listed: Functions,
              capable: set[tuple[int, int, int]]) -> str | None:
    """Why the kernel's list is not QEMU's, or None. CAPABLE are the
    functions whose MSI-X table the kernel was to open."""
    if found.keys() != listed.keys():
        return (f"the functions are {sorted(found)}, QEMU has "
                f"{sorted(listed)}")
    for where, function in sorted(found.items()):
        other = replace(listed[where], msix=function.msix)
        if function != other:
            return f"{where}: the kernel says {function}, QEMU {other}"
        if (function.msix is not None) != (where in capable):
            return f"{where}: MSI-X entries {function.msix}"
    return None


def config_space(guest: "Guest", where: tuple[int, int, int]) -> bytes:
    """The first 256 bytes of a function's configuration space, from the
    guest's physical memory."""
    bus, slot, number = where
    return physical_bytes(
        guest, ECAM + (bus << 20) + (slot << 15) + (number << 12), 256)


def msix_capability(space: bytes) -> int | None:
    at, seen = space[0x34], 0
    while at >= 0x40 and space[at] != 0x11 and seen < 48:
        at, seen = space[at + 1], seen + 1
    return at if at >= 0x40 and space[at] == 0x11 else None


def check_pci_controls(lines: list[str], listed: Functions,
                       capable: set[tuple[int, int, int]]) -> None:
    """judge_pci refuses these changes of a report it took."""
    bar = next(line for line in lines if PCI_BAR.fullmatch(line))
    msix = next(line for line in lines if PCI_MSIX.fullmatch(line))
    functions = [n for n, line in enumerate(lines)
                 if PCI_FUNCTION.fullmatch(line)]
    count = f"takibi amd64: pci functions {len(functions) - 1:#x} of " \
        f"{len(functions) - 1:#x}, complete"
    changes = {
        # The first function of QEMU's q35, the host bridge, has no BAR.
        "a function missing": lines[:functions[0]]
        + lines[functions[0] + 1:-1] + [count],
        "a BAR missing": [line for line in lines if line != bar],
        "a BAR elsewhere": [line.replace("-0x", "0-0x", 1)
                            if line == bar else line for line in lines],
        "no MSI-X": [line for line in lines if line != msix],
    }
    for name, changed in changes.items():
        try:
            problem = judge_pci(parse_pci(changed), listed, capable)
        except LaneError:
            continue
        if problem is None:
            raise LaneError(f"the PCI judge passed {name}")


def check_msix(guest: "Guest", function: Function,
               where: tuple[int, int, int]) -> None:
    """Configuration space and the MSI-X table in the guest's memory."""
    space = config_space(guest, where)
    at = msix_capability(space)
    assert at is not None
    control, place = struct.unpack_from("<HI", space, at + 2)
    entries = (control & 0x7FF) + 1
    if control & 0xC000 != 0x8000 or entries != function.msix:
        raise LaneError(f"{where}: MSI-X control {control:#x}, the kernel "
                        f"said {function.msix} entries")
    bar = next((bar for bar in function.bars if bar.number == place & 7), None)
    if bar is None:
        raise LaneError(f"{where}: the table is in no BAR")
    table = physical_bytes(guest, bar.address + (place & ~7), entries * 16)
    found = list(struct.iter_unpack("<IIII", table))
    if found[0] != MSIX_ENTRY_0:
        raise LaneError(f"{where}: MSI-X entry 0 is {found[0]}")
    unmasked = [n for n, entry in enumerate(found) if not entry[3] & 1]
    if unmasked:
        raise LaneError(f"{where}: unmasked MSI-X entries {unmasked}")


def check_device_pages(listing: str, listed: Functions) -> None:
    """`info tlb`, the device space: uncached, not executable, not for ring 3,
    the whole configuration window and otherwise only pages of memory BARs."""
    bars = [(bar.address & ~(PAGE - 1), bar.address + bar.size)
            for function in listed.values() for bar in function.bars
            if bar.memory]
    window: set[int] = set()
    tables = 0
    for line in listing.splitlines():
        match = re.match(r"([0-9a-f]{16}): ([0-9a-f]{16}) (\S{9})", line)
        if not match:
            raise LaneError(f"unknown `info tlb` line {line!r}")
        virtual, physical, flags = int(match[1], 16), int(match[2], 16), \
            match[3]
        if not DEVICE_SPACE <= virtual < DEVICE_SPACE + DEVICE_SPACE_BYTES:
            continue
        if flags[0] != "X" or flags[7] == "U" or flags[5:7] != "CT" \
                or flags[8] != "W":
            raise LaneError(f"a device page with these flags: {line!r}")
        if flags[2] == "P":
            if not ECAM <= physical < ECAM + ECAM_BYTES:
                raise LaneError(f"a large page outside the window: {line!r}")
            window.add(physical)
        elif any(first <= physical < end for first, end in bars):
            tables += 1
        else:
            raise LaneError(f"a device page in no BAR: {line!r}")
    if window != set(range(ECAM, ECAM + ECAM_BYTES, LARGE_PAGE)):
        raise LaneError(f"{len(window)} large pages of the window are mapped")
    if not tables:
        raise LaneError("no MSI-X table is mapped")


def check_device_controls(guest: "Guest", function: Function,
                          where: tuple[int, int, int], listing: str,
                          listed: Functions) -> None:
    """check_device_pages and check_msix refuse these changes of what they
    took."""
    lines = listing.splitlines()
    first = next(n for n, line in enumerate(lines)
                 if line.startswith(f"{DEVICE_SPACE:016x}: "))
    changes = {
        "a page of the window missing": lines[:first] + lines[first + 1:],
        "a cached device page": lines[:first]
        + [lines[first].replace("CT", "--")] + lines[first + 1:],
        "a device page over RAM": lines
        + [f"{DEVICE_SPACE + LARGE_PAGE - PAGE:016x}: {0x100000:016x} "
           "X---ACT-W"],
    }
    for name, changed in changes.items():
        try:
            check_device_pages("\n".join(changed), listed)
        except LaneError:
            continue
        raise LaneError(f"the page judge passed {name}")
    try:
        check_msix(guest, replace(function, msix=(function.msix or 0) + 1),
                   where)
    except LaneError:
        return
    raise LaneError("the MSI-X judge passed another table size")


def check_pci(guest: "Guest", serial: bytes, listing: str) -> None:
    lines = split_reports(serial)[2]
    listed = qemu_functions(guest.command("query-pci"))
    found = parse_pci(lines)
    capable = {where for where, function in listed.items()
               if function.vendor == VIRTIO_VENDOR
               and msix_capability(config_space(guest, where)) is not None}
    if not capable:
        raise LaneError("no virtio function with MSI-X")
    problem = judge_pci(found, listed, capable)
    if problem:
        raise LaneError(f"the PCI report: {problem}")
    check_pci_controls(lines, listed, capable)
    for where in capable:
        check_msix(guest, found[where], where)
    check_device_pages(listing, listed)
    where = min(capable)
    check_device_controls(guest, found[where], where, listing, listed)
    print(f"amd64-boot-qemu: {len(found)} PCI functions equal QEMU's list, "
          f"{sum(f.msix is not None for f in found.values())} with MSI-X set")


@dataclass
class Firmware:
    """The addresses the kernel reported of the firmware's data."""
    regions: list[tuple[int, int]]
    image: tuple[int, int]
    rsdp: int
    tables: list[tuple[str, int]]
    xsdt: int
    dsdt: int


def machine_lines(cpus: int) -> list[str]:
    """What the ACPI tables of QEMU's q35 under OVMF say, before the DSDT."""
    return [f"takibi amd64: {line}" for line in (
        *(f"cpu apic id {n}" for n in range(cpus)),
        f"cpus {cpus} of {cpus}",
        "local apic at 00000000fee00000, 8259 present",
        "io apic id 0 at 00000000fec00000 first line 0",
        "io apics 1 of 1",
        "irq 0 to line 2 high edge",
        "irq 5 to line 5 high level",
        "irq 9 to line 9 high level",
        "irq 10 to line 10 high level",
        "irq 11 to line 11 high level",
        "pci segment 0 buses 0 to 255 at 00000000e0000000",
        "pci windows 1 of 1")]


REGISTER_LINES = [f"takibi amd64: {line}" for line in (
    "pm1a control port 0000000000000604",
    "pm1b control absent",
    "reset port 0000000000000cf9",
    "reset value 15",
    "hpet at 00000000fed00000")]


def parse_firmware(lines: list[str], cpus: int,
                   command_line: str | None) -> Firmware:
    """The report of the firmware's data, or LaneError."""
    rest = list(lines)

    def take(pattern: re.Pattern[str], what: str) -> re.Match[str]:
        match = pattern.fullmatch(rest[0]) if rest else None
        if not match:
            raise LaneError(f"no {what}: {rest[:1]}")
        del rest[0]
        return match

    def expect(wanted: list[str]) -> None:
        if rest[:len(wanted)] != wanted:
            raise LaneError(f"not {wanted}: {rest[:len(wanted)]}")
        del rest[:len(wanted)]

    regions = []
    while rest and MEMORY_LINE.fullmatch(rest[0]):
        match = take(MEMORY_LINE, "memory region")
        regions.append((int(match[1], 16), int(match[2], 16)))
    stated = take(REGIONS_LINE, "region count")
    total = sum(size for _, size in regions)
    if (int(stated[1]), int(stated[2]), int(stated[3])) != (
            len(regions), len(regions), total):
        raise LaneError(f"{len(regions)} regions of {total} bytes, but "
                        f"{stated[0]!r}")
    past = PAGE
    for base, size in regions:
        if base % PAGE or size % PAGE or not size or base < past:
            raise LaneError(f"a bad or unsorted region {base:#x}+{size:#x}")
        past = base + size
    if past > MEMORY_MIB << 20 or total < (MEMORY_MIB - FIRMWARE_MIB) << 20:
        raise LaneError(f"{total} bytes up to {past:#x} of a guest of "
                        f"{MEMORY_MIB} MiB")

    def usable(address: int) -> bool:
        return any(base <= address < base + size for base, size in regions)

    match = take(IMAGE_LINE, "image range")
    image = (int(match[1], 16), int(match[2], 16))
    if not any(base <= image[0] and image[0] + image[1] <= base + size
               for base, size in regions):
        raise LaneError(f"the image is in no usable region: {match[0]!r}")
    expect([f"takibi amd64: command line: {command_line}"
            if command_line is not None
            else "takibi amd64: no command line"])
    rsdp = int(take(RSDP_LINE, "RSDP")[1], 16)
    tables, read = [], []
    while rest and TABLE_LINE.fullmatch(rest[0]):
        match = take(TABLE_LINE, "table")
        tables.append((match[1], int(match[2], 16)))
        if match[3] == "read":
            read.append(match[1])
    if sorted(read) != TABLES_READ:
        raise LaneError(f"the tables read are {read}, not {TABLES_READ}")
    xsdt = int(take(XSDT_LINE, "walked XSDT")[1], 16)
    expect(machine_lines(cpus))
    dsdt = int(take(DSDT_LINE, "DSDT")[1], 16)
    expect(REGISTER_LINES)
    if rest:
        raise LaneError(f"unexpected lines {rest}")
    for address in (rsdp, xsdt, dsdt, *(address for _, address in tables)):
        if usable(address):
            raise LaneError(f"ACPI data at {address:#x}, in usable memory")
    return Firmware(regions, image, rsdp, tables, xsdt, dsdt)


def boot_printed(lines: list[str]) -> bool:
    """Whether LINES begin with the whole boot."""
    return len(lines) >= len(BOOT_LINES) and all(
        pattern.fullmatch(line) for pattern, line in zip(BOOT_LINES, lines))


def judge_boot(serial: bytes, sym: dict[str, int], cpus: int = 1,
               command_line: str | None = None) -> str | None:
    """Why the boot did not reach its end, or None."""
    lines, firmware, pci = split_reports(serial)
    try:
        parse_pci(pci)
    except LaneError as error:
        return f"the PCI report: {error}"
    if len(lines) != len(BOOT_LINES) + 2 or not boot_printed(lines) \
            or lines[-1] != LAST_LINE:
        return f"the boot lines are {lines}"
    try:
        parse_firmware(firmware, cpus, command_line)
    except LaneError as error:
        return f"the firmware's data: {error}"
    return report(lines[len(BOOT_LINES)], 14, 2, sym, stack_of(sym, "boot"),
                  sym["amd64_boot_stack_guard"])


def judge_clock(serial: bytes, host_seconds: float) -> str | None:
    """Why the kernel's clock does not agree with the TSC and with
    HOST_SECONDS, the time this runner saw between the two timing lines."""
    lines = split_reports(serial)[0]
    rates = BOOT_LINES[5].fullmatch(lines[5])
    timed = TIMING_REPORT.fullmatch(lines[8])
    assert rates and timed, "judge_boot matched these lines"
    if not APIC_TIMER_KHZ * 0.95 <= int(rates[2]) <= APIC_TIMER_KHZ * 1.05:
        return f"the APIC timer is not {APIC_TIMER_KHZ} kHz: {lines[5]!r}"
    ticks, clock, tsc = (int(timed[n]) for n in (1, 2, 3))
    if not 64 <= ticks <= 68:
        return f"not 64 ticks: {lines[8]!r}"
    # A tick may arrive between the count and either read of the clock.
    if abs(clock - ticks * TICK_NS) > 2 * TICK_NS:
        return f"the clock is not the tick count: {lines[8]!r}"
    if not CLOCK_LOW * clock <= tsc <= CLOCK_HIGH * clock:
        return f"the TSC disagrees with the clock: {lines[8]!r}"
    if not CLOCK_LOW * clock <= host_seconds * 1e9 <= CLOCK_HIGH * clock:
        return (f"this runner saw {host_seconds:.3f} s where the clock says "
                f"{clock / 1e9:.3f} s")
    return None


def check_firmware_controls(serial: bytes, sym: dict[str, int], cpus: int,
                            command_line: str | None) -> None:
    """judge_boot refuses these changes of a report it took."""
    text = serial.decode("latin-1")
    first = MEMORY_LINE.search(text)
    assert first, "judge_boot matched a memory line"
    changes = {
        "a region listed twice": (first[0], f"{first[0]}\r\n{first[0]}"),
        "a CPU missing": ("takibi amd64: cpu apic id 0\r\n", ""),
        "a table not read": (" read\r\n", " skipped\r\n"),
        "another command line": (
            ("command line: " + command_line, "command line: x")
            if command_line is not None
            else ("no command line", "command line: x")),
    }
    for name, (old, new) in changes.items():
        if old not in text:
            raise LaneError(f"control {name!r}: nothing to change")
        changed = text.replace(old, new, 1).encode("latin-1")
        if judge_boot(changed, sym, cpus, command_line) is None:
            raise LaneError(f"the boot judge passed {name}")


def physical_bytes(guest: "Guest", address: int, count: int) -> bytes:
    """COUNT bytes of the guest's physical memory."""
    listing = guest.monitor(f"xp /{count}bx {address:#x}")
    found = bytes(int(value, 16) for line in listing.splitlines()
                  for value in re.findall(r"0x([0-9a-f]{2})\b",
                                          line.partition(":")[2]))
    if len(found) != count:
        raise LaneError(f"`xp` answered {listing!r}")
    return found


def check_table_addresses(guest: "Guest", firmware: Firmware) -> None:
    """The guest's memory holds at the reported addresses what they were
    reported as, and the XSDT names the reported tables and no other."""
    rsdp = physical_bytes(guest, firmware.rsdp, 36)
    if rsdp[:8] != b"RSD PTR ":
        raise LaneError(f"no RSDP at {firmware.rsdp:#x}: {rsdp[:8]!r}")
    if struct.unpack_from("<Q", rsdp, 24)[0] != firmware.xsdt:
        raise LaneError(f"the RSDP does not name the XSDT {firmware.xsdt:#x}")
    header = physical_bytes(guest, firmware.xsdt, 36)
    length = struct.unpack_from("<I", header, 4)[0]
    if header[:4] != b"XSDT" or not 36 < length <= PAGE:
        raise LaneError(f"no XSDT at {firmware.xsdt:#x}: {header[:8]!r}")
    body = physical_bytes(guest, firmware.xsdt + 36, length - 36)
    named = [value for value, in struct.iter_unpack("<Q", body)]
    if named != [address for _, address in firmware.tables]:
        raise LaneError(f"the XSDT names {[hex(a) for a in named]}, the "
                        f"kernel reported {firmware.tables}")
    for signature, address in (*firmware.tables, ("DSDT", firmware.dsdt)):
        found = physical_bytes(guest, address, 4)
        if found != signature.encode("latin-1"):
            raise LaneError(f"{found!r} at {address:#x}, not {signature}")


def check_image_range(listing: str, firmware: Firmware,
                      sym: dict[str, int]) -> None:
    """The reserved range is where the image's pages are."""
    base = sym["amd64_image_base"]
    text = sym["amd64_text_start"]
    match = re.search(f"^{text:016x}: {HEX} ", listing, re.MULTILINE)
    if not match:
        raise LaneError("`info tlb` does not list the first page of text")
    found = (int(match[1], 16) - (text - base), sym["amd64_image_end"] - base)
    if firmware.image != found:
        raise LaneError(f"the image is at {found[0]:#x}+{found[1]:#x}, the "
                        f"kernel reserved {firmware.image[0]:#x}+"
                        f"{firmware.image[1]:#x}")


def check_firmware_memory(guest: "Guest", serial: bytes, listing: str,
                          sym: dict[str, int], cpus: int,
                          command_line: str | None) -> None:
    firmware = parse_firmware(split_firmware(our_lines(serial))[1], cpus,
                              command_line)
    check_image_range(listing, firmware, sym)
    check_table_addresses(guest, firmware)
    # The reading of the memory refuses a wrong address.
    wrong = replace(firmware, dsdt=firmware.dsdt + 8)
    try:
        check_table_addresses(guest, wrong)
    except LaneError:
        return
    raise LaneError("a wrong DSDT address passed the memory check")


def expected_pages(sym: dict[str, int], firmware: Firmware) \
        -> dict[int, tuple[bool, bool, bool]]:
    """(no-execute, writable, 2 MiB) of every page the kernel's tables must
    map: the image, the local APIC's page and the direct map of RAM."""
    pages = {LAPIC_ADDRESS: (True, True, False)}
    guards = {sym[name] for name in GUARDS}
    for page in range(sym["amd64_text_start"], sym["amd64_image_end"], PAGE):
        if page in guards:
            continue
        if page < sym["amd64_text_end"]:
            pages[page] = (False, False, False)
        else:
            pages[page] = (True, page >= sym["amd64_rodata_end"], False)
    # The frames of text and read-only data: not writable by a second address.
    load = firmware.image[0] - sym["amd64_image_base"]
    low, high = (sym["amd64_text_start"] + load,
                 sym["amd64_rodata_end"] + load)
    for base, size in firmware.regions:
        frame = base
        while frame < base + size:
            large = (frame % LARGE_PAGE == 0
                     and base + size - frame >= LARGE_PAGE
                     and (frame >= high or frame + LARGE_PAGE <= low))
            pages[DIRECT_MAP + frame] = (True, not low <= frame < high, large)
            frame += LARGE_PAGE if large else PAGE
    return pages


def tlb_leaf(line: str) -> tuple[int, int, str]:
    """(address, frame, flags) of one line of `info tlb`."""
    match = re.match(r"([0-9a-f]{16}): ([0-9a-f]{16}) (\S{9})", line)
    if not match:
        raise LaneError(f"unknown `info tlb` line {line!r}")
    return int(match[1], 16), int(match[2], 16), match[3]


def writable_text_pages(listing: str, sym: dict[str, int],
                        firmware: Firmware) -> list[tuple[int, int]]:
    """(address, bytes) of every writable page of `info tlb` that reaches a
    frame of the image's text or read-only data. A large page is 2 MiB: the
    kernel makes no larger one."""
    load = firmware.image[0] - sym["amd64_image_base"]
    low, high = (sym["amd64_text_start"] + load,
                 sym["amd64_rodata_end"] + load)
    found = []
    for line in listing.splitlines():
        address, frame, flags = tlb_leaf(line)
        size = LARGE_PAGE if flags[2] == "P" else PAGE
        if flags[8] == "W" and frame < high and low < frame + size:
            found.append((address, size))
    return found


def check_text_sealed(listing: str, sym: dict[str, int],
                      firmware: Firmware) -> None:
    """No writable page, at whatever address, reaches the text or the
    read-only data (#2806)."""
    found = writable_text_pages(listing, sym, firmware)
    if found:
        shown = ", ".join(f"{address:#x}" for address, _ in found[:4])
        raise LaneError(f"{len(found)} writable pages reach the image's text "
                        f"or read-only data: {shown}")


def check_unsealed_tables(listing: str, sym: dict[str, int],
                          firmware: Firmware) -> None:
    """The planted image's direct map writes the first frame of the text, and
    nothing outside the direct map does."""
    alias = (DIRECT_MAP + firmware.image[0] + sym["amd64_text_start"]
             - sym["amd64_image_base"])
    found = writable_text_pages(listing, sym, firmware)
    if not any(address <= alias < address + size for address, size in found):
        raise LaneError(f"the unsealed direct map does not write {alias:#x}")
    if not all(DIRECT_MAP <= address < DIRECT_MAP + DIRECT_MAP_BYTES
               for address, _ in found):
        raise LaneError("the unsealed image writes its text outside the "
                        "direct map too")
    try:
        check_text_sealed(listing, sym, firmware)
    except LaneError:
        return
    raise LaneError("the text check passed an unsealed direct map")


def check_tables(listing: str, sym: dict[str, int],
                 firmware: Firmware) -> None:
    """`info tlb` outside the device space, which check_device_pages judges:
    exactly the pages of expected_pages, W^X, none for ring 3, the APIC's
    uncached and each page of the direct map onto its own frame."""
    found = {}
    for line in listing.splitlines():
        address, frame, flags = tlb_leaf(line)
        if DEVICE_SPACE <= address < DEVICE_SPACE + DEVICE_SPACE_BYTES:
            continue
        if flags[7] == "U":
            raise LaneError(f"a page of ring 3: {line!r}")
        # PCD and PWT: PAT entry 3, uncached.
        if address == LAPIC_ADDRESS and flags[5:7] != "CT":
            raise LaneError(f"the local APIC's page is cached: {line!r}")
        if DIRECT_MAP <= address < DIRECT_MAP + DIRECT_MAP_BYTES \
                and frame != address - DIRECT_MAP:
            raise LaneError(f"the direct map is not of this frame: {line!r}")
        found[address] = (flags[0] == "X", flags[8] == "W", flags[2] == "P")
    expected = expected_pages(sym, firmware)
    differ = sorted(page for page in found.keys() | expected.keys()
                    if found.get(page) != expected.get(page))
    if differ:
        shown = ", ".join(f"{page:#x} is {found.get(page)} not "
                          f"{expected.get(page)}" for page in differ[:4])
        raise LaneError(f"{len(differ)} pages differ (no-execute, writable, "
                        f"2 MiB): {shown}")


def check_table_controls(listing: str, sym: dict[str, int],
                         firmware: Firmware) -> None:
    """check_tables and check_text_sealed refuse these changes of a listing
    that they took."""
    lines = listing.splitlines()
    text = (sym["amd64_text_start"] - sym["amd64_image_base"]
            + firmware.image[0])
    alias = f"{DIRECT_MAP + text:016x}: "
    at = next(n for n, line in enumerate(lines) if line.startswith(alias))
    head, flags = lines[at].rsplit(" ", 1)
    changes = {
        "a writable second address of the text":
            lines[:at] + [f"{head} {flags[:8]}W"] + lines[at + 1:],
        "a page missing from the direct map": lines[:at] + lines[at + 1:],
        "another frame in the direct map":
            lines[:at]
            + [f"{alias}{text + PAGE:016x} {flags}"] + lines[at + 1:],
    }
    for name, changed in changes.items():
        try:
            check_tables("\n".join(changed), sym, firmware)
        except LaneError:
            continue
        raise LaneError(f"the table check passed {name}")
    # check_tables reads no frame of a page of the image: a data page over the
    # text is for check_text_sealed.
    data = next(n for n, line in enumerate(lines)
                if sym["amd64_rodata_end"] <= tlb_leaf(line)[0]
                < sym["amd64_image_end"] and tlb_leaf(line)[2][8] == "W")
    address, _, data_flags = tlb_leaf(lines[data])
    for name, changed in (
            ("a writable second address of the text",
             changes["a writable second address of the text"]),
            ("a data page of the image over a text frame",
             lines[:data] + [f"{address:016x}: {text:016x} {data_flags}"]
             + lines[data + 1:])):
        try:
            check_text_sealed("\n".join(changed), sym, firmware)
        except LaneError:
            continue
        raise LaneError(f"the text check passed {name}")


def register(registers: str, name: str) -> int:
    match = re.search(rf"\b{name} ?=([0-9a-f]+)", registers)
    if not match:
        raise LaneError(f"`info registers` names no {name}")
    return int(match[1], 16)


def check_control_registers(registers: str) -> None:
    for name, bits in (("CR0", (16,)), ("CR4", (7, 9, 20, 21)),
                       ("EFER", (11,))):
        value = register(registers, name)
        for bit in bits:
            if not value >> bit & 1:
                raise LaneError(f"{name} is {value:#x}: bit {bit} is clear")
    # OSXSAVE: AVX, whose state FXSAVE does not save, must raise #UD (#2710).
    value = register(registers, "CR4")
    if value >> 18 & 1:
        raise LaneError(f"CR4 is {value:#x}: bit 18 is set")
    # FSGSBASE: a program could write a kernel-half GS base (#2761).
    value = register(registers, "CR4")
    if value >> 16 & 1:
        raise LaneError(f"CR4 is {value:#x}: bit 16 is set")


def check_process_root(registers: str, sym: dict[str, int],
                       firmware: Firmware) -> None:
    """CR3 names the first process root, at its physical address (#2803)."""
    root = (firmware.image[0] + sym["amd64_first_root"]
            - sym["amd64_image_base"])
    value = register(registers, "CR3")
    if value != root:
        raise LaneError(f"CR3 is {value:#x}, not the process root {root:#x}")


def check_handler_stack(registers: str, sym: dict[str, int],
                        name: str) -> None:
    low, top = stack_of(sym, name)
    rsp = register(registers, "RSP")
    if not low <= rsp < top:
        raise LaneError(f"the handler is not on the {name} stack: "
                        f"rsp {rsp:#x}")


class Guest:
    """The image on a disk the firmware boots, or with COMMAND_LINE handed to
    it by QEMU."""

    def __init__(self, work: Path, image: bytes, log: Path, cpus: int = 1,
                 command_line: str | None = None,
                 devices: list[str] | None = None) -> None:
        # When this runner first saw each line it is asked to time.
        self.seen: dict[str, float] = {}
        if command_line is None:
            boot = work / "disk" / "EFI" / "BOOT"
            boot.mkdir(parents=True)
            (boot / "BOOTX64.EFI").write_bytes(image)
            source = ["-drive",
                      f"if=none,id=disk,format=raw,readonly=on,file=fat:{work}/disk",
                      "-device", "virtio-blk-pci,drive=disk"]
        else:
            (work / "takibi.efi").write_bytes(image)
            source = ["-kernel", str(work / "takibi.efi"),
                      "-append", command_line]
        self.log = log
        log.unlink(missing_ok=True)
        monitor = str(work / "qmp")
        self.process = subprocess.Popen(
            [QEMU, "-machine", "q35", "-cpu", "qemu64,+smep,+smap",
             "-smp", str(cpus),
             "-m", str(MEMORY_MIB), "-display", "none", "-monitor", "none",
             "-nic", "none", "-no-reboot", "-serial", f"file:{log}",
             "-qmp", f"unix:{monitor},server,nowait",
             "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={FIRMWARE}",
             "-drive", f"if=pflash,format=raw,unit=1,readonly=on,file={VARIABLES}",
             *source, *(devices or [])],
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

    def await_line(self, line: str) -> None:
        deadline = time.monotonic() + TIMEOUT_SECONDS
        while (line + "\r\n").encode() not in self.serial():
            if self.process.poll() is not None or time.monotonic() > deadline:
                raise LaneError(f"no {line!r}: {our_lines(self.serial())}")
            time.sleep(0.005)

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
        lines = split_reports(guest.serial())[0]
        print(f"amd64-boot-qemu: {lines[5]}")
        print(f"amd64-boot-qemu: {lines[8]}, runner "
              f"{guest.seen['end'] - guest.seen['begin']:.3f} s")
        check_firmware_controls(guest.serial(), sym, 1, None)
        registers = guest.monitor("info registers")
        check_control_registers(registers)
        listing = guest.monitor("info tlb")
        firmware = parse_firmware(split_reports(guest.serial())[1], 1, None)
        check_process_root(registers, sym, firmware)
        # The judge refuses the image reported a page higher.
        try:
            check_process_root(registers, sym, replace(
                firmware, image=(firmware.image[0] + PAGE, firmware.image[1])))
        except LaneError:
            pass
        else:
            raise LaneError("another CR3 passed the process root check")
        check_text_sealed(listing, sym, firmware)
        check_tables(listing, sym, firmware)
        check_table_controls(listing, sym, firmware)
        check_firmware_memory(guest, guest.serial(), listing, sym, 1, None)
        check_pci(guest, guest.serial(), listing)
        guest.command("inject-nmi")
        guest.await_reports(2)
        lines = split_reports(guest.serial())[0]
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
        lines = split_reports(guest.serial())[0]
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


def run_command_line(work: Path, image: bytes, sym: dict[str, int],
                     log: Path) -> None:
    guest = Guest(work, image, log, COMMAND_LINE_CPUS, COMMAND_LINE,
                  PCI_DEVICES)
    try:
        guest.await_reports(1)
        problem = judge_boot(guest.serial(), sym, COMMAND_LINE_CPUS,
                             COMMAND_LINE)
        if problem:
            raise LaneError(problem)
        check_firmware_controls(guest.serial(), sym, COMMAND_LINE_CPUS,
                                COMMAND_LINE)
        listing = guest.monitor("info tlb")
        check_firmware_memory(guest, guest.serial(), listing, sym,
                              COMMAND_LINE_CPUS, COMMAND_LINE)
        check_pci(guest, guest.serial(), listing)
    finally:
        guest.stop()


def event_results(lines: list[str]) -> list[str]:
    """The lines of the event wait cases among LINES."""
    return [line for line in lines
            if re.fullmatch("takibi amd64: (PASS|FAIL) event wait: .*", line)]


def judge_planted_hang(guest: "Guest", plant: amd64_boot_plants.Plant,
                       sym: dict[str, int]) -> None:
    """The cases before PLANT's passed, and the CPU is halted, with
    interrupts unmasked, in the check."""
    wanted = [EVENT_LINE + case for case in amd64_boot_plants.CASES[
        :amd64_boot_plants.CASES.index(plant.case)]]
    guest.await_line(wanted[-1])
    time.sleep(HANG_SECONDS)
    lines = our_lines(guest.serial())
    if event_results(lines) != wanted or lines[-1] != wanted[-1]:
        raise LaneError(f"the planted image did not stop in "
                        f"{plant.case!r}: {lines}")
    registers = guest.monitor("info registers")
    low = sym["amd64_event_check"]
    high = min(value for value in sym.values() if value > low)
    if register(registers, "HLT") != 1 or not register(registers, "RFL") \
            & 0x200 or not low <= register(registers, "RIP") < high:
        raise LaneError(f"the planted image is not halted in "
                        f"amd64_event_check: {registers}")


def judge_planted_failure(guest: "Guest", plant: amd64_boot_plants.Plant,
                          sym: dict[str, int]) -> None:
    """The boot ends, PLANT's case and no other printed FAIL, and judge_boot
    refuses that."""
    guest.await_reports(1)
    wanted = [EVENT_LINE + case if case != plant.case
              else f"takibi amd64: FAIL event wait: {case}"
              for case in amd64_boot_plants.CASES]
    found = event_results(our_lines(guest.serial()))
    if found != wanted:
        raise LaneError(f"the planted image printed {found}, not {wanted}")
    if judge_boot(guest.serial(), sym) is None:
        raise LaneError("the boot judge passed a failed case")


def build_plant(work: Path, plant: amd64_boot_plants.Plant,
                assembled: list[Path], compiler: list[str]) \
        -> tuple[Path, Path]:
    try:
        return amd64_boot_plants.build(plant, work, assembled, compiler)
    except ValueError as error:
        raise LaneError(str(error)) from error


def run_plant(work: Path, plant: amd64_boot_plants.Plant,
              assembled: list[Path], compiler: list[str], log: Path) -> None:
    elf, efi = build_plant(work, plant, assembled, compiler)
    sym = symbols(str(elf))
    guest = Guest(work, efi.read_bytes(), log)
    try:
        judge = judge_planted_hang if plant.hangs else judge_planted_failure
        judge(guest, plant, sym)
    finally:
        guest.stop()
    print(f"amd64-boot-qemu: plant {plant.name} refused by the case "
          f"{plant.case!r}")


def run_unsealed(work: Path, assembled: list[Path], compiler: list[str],
                 log: Path) -> None:
    """The control of check_text_sealed: an image that seals nothing boots,
    and its tables are refused (#2806)."""
    plant = amd64_boot_plants.UNSEALED_TEXT
    elf, efi = build_plant(work, plant, assembled, compiler)
    sym = symbols(str(elf))
    guest = Guest(work, efi.read_bytes(), log)
    try:
        guest.await_reports(1)
        listing = guest.monitor("info tlb")
        firmware = parse_firmware(split_reports(guest.serial())[1], 1, None)
        check_unsealed_tables(listing, sym, firmware)
    finally:
        guest.stop()
    print(f"amd64-boot-qemu: plant {plant.name} refused by the text check")


def main(argv: list[str]) -> int:
    split = argv.index("--") if "--" in argv else 0
    if split < 4 or split + 1 >= len(argv):
        print("usage: run_amd64_boot_qemutest.py <kernel.elf> <takibi.efi> "
              "<assembly object>... -- <compiler> ...", file=sys.stderr)
        return 2
    compiler = argv[split + 1:]
    assembled = [Path(name).resolve() for name in argv[3:split]]
    lease(COMMAND_LINE_CPUS)
    missing = [str(path) for path in (FIRMWARE, VARIABLES)
               if not path.is_file()]
    if missing:
        print(f"FAIL amd64-boot-qemu: no {', '.join(missing)} (package ovmf)",
              file=sys.stderr)
        return 1
    sym = symbols(argv[1])
    image = Path(argv[2]).read_bytes()
    logs = Path(argv[2]).parent
    guests = [(name, partial(run, image=image, sym=sym))
              for name, run in (("boot", run_boot), ("overflow", run_overflow),
                                ("command-line", run_command_line))]
    guests += [(f"plant-{plant.name}",
                partial(run_plant, plant=plant, assembled=assembled,
                        compiler=compiler))
               for plant in amd64_boot_plants.PLANTS]
    guests.append((f"plant-{amd64_boot_plants.UNSEALED_TEXT.name}",
                   partial(run_unsealed, assembled=assembled,
                           compiler=compiler)))
    for name, run in guests:
        log = logs / f"qemu-{name}.serial.log"
        with tempfile.TemporaryDirectory(prefix="takibi-amd64-") as work:
            try:
                run(Path(work), log=log)
            except (LaneError, OSError) as error:
                print(f"FAIL amd64-boot-qemu: {name} guest: {error} "
                      f"(serial log {log})", file=sys.stderr)
                return 1
    print("PASS amd64-boot-qemu: UEFI boot, memory map, command line and ACPI "
          "tables of q35 with 1 and 4 CPUs, the PCI functions and BARs against "
          "QEMU's list with MSI-X set in virtio ones, timer ticks and the "
          "clock against the TSC and the host, deliberate fault, page tables and "
          "control registers, NMI, a planted stack overflow reported as a "
          "double fault and refused as a boot, each event wait case "
          "refusing its planted defect, and no writable page over the text, "
          "which an image with an unsealed direct map fails")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
