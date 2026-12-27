#!/usr/bin/env python3
"""Controls for the AMD64 boot image builder and its check (#2671).

A small kernel given as an ELF file is read, built into an image and judged;
then one field or byte at a time is damaged and the check must name the rule.
The builder's own refusals are planted too. No firmware and no boot loader
runs here.
"""

from __future__ import annotations

import struct
import sys

from build_amd64_boot_image import ImageError, Section, build, elf_sections
from buildcheck_amd64_boot_image import problems
from pass_line import CaseCount, report_pass

CASES = CaseCount()

BASE = 0xFFFFFFFF80000000
TEXT = bytes([0xF4, 0xEB, 0xFD]) * 100
RODATA = b"takibi\0" * 3
DATA = bytes(range(16))


def elf(segments: list[tuple[int, int, bytes, int]], entry: int) -> bytes:
    """An ELF64 x86-64 executable of (flags, address, bytes, memory bytes)."""
    header = bytearray(64)
    header[:6] = b"\x7fELF\x02\x01"
    struct.pack_into("<HHIQQQIHHH", header, 16, 2, 62, 1, entry, 64, 0, 0, 64,
                     56, len(segments))
    offset = 64 + 56 * len(segments)
    table = bytearray()
    body = bytearray()
    for flags, address, data, memory in segments:
        table += struct.pack("<IIQQQQQQ", 1, flags, offset + len(body),
                             address, address, len(data), memory, 0x1000)
        body += data
    return bytes(header + table + body)


KERNEL = elf([(5, BASE + 0x1000, TEXT, len(TEXT)),
              (4, BASE + 0x2000, RODATA, len(RODATA)),
              (6, BASE + 0x3000, DATA, 0x2001)], BASE + 0x1003)
PE = 0x40
OPTIONAL = PE + 24
TABLE = OPTIONAL + 112 + 8 * 6


def refused(image: bytes, offset: int, form: str, value: int,
            rule: str) -> str | None:
    CASES.note()
    damaged = bytearray(image)
    struct.pack_into("<" + form, damaged, offset, value)
    found, _ = problems(bytes(damaged))
    if any(rule in line for line in found):
        return None
    return f"damage at {offset:#x} = {value:#x}: wanted {rule!r}, got {found}"


def build_refused(rule: str, sections: list[Section], entry: int) -> str | None:
    CASES.note()
    try:
        build(sections, entry)
    except ImageError as error:
        return None if rule in str(error) else \
            f"builder said {error!s}, wanted {rule!r}"
    return f"builder accepted the input that should give {rule!r}"


def elf_refused(rule: str, data: bytes) -> str | None:
    CASES.note()
    try:
        elf_sections(data)
    except ImageError as error:
        return None if rule in str(error) else \
            f"ELF reader said {error!s}, wanted {rule!r}"
    return f"ELF reader accepted the input that should give {rule!r}"


def main() -> int:
    sections, entry = elf_sections(KERNEL)
    image = build(sections, entry)
    failures: list[str | None] = []

    CASES.note()
    found, count = problems(image)
    if found or count != 3:
        failures.append(f"the undamaged image: {count} sections, {found}")
    CASES.note()
    layout = [(s.kind, s.rva, s.memory_bytes) for s in sections]
    want = [("text", 0x1000, len(TEXT)), ("rodata", 0x2000, len(RODATA)),
            ("data", 0x3000, 0x2001)]
    if layout != want or entry != 0x1003 or len(image) != 0x4000 \
            or image[0x1000:0x1000 + len(TEXT)] != TEXT \
            or image[0x3000:0x3010] != DATA \
            or struct.unpack_from("<I", image, OPTIONAL + 56)[0] != 0x6000:
        failures.append(f"layout {layout}, entry {entry:#x}, "
                        f"{len(image)} bytes")

    # One rule, one damage. Offsets are those of the documents.
    damage = [
        (0x00, "B", 0x5A, "no MZ signature"),
        (0x3C, "I", 0x100000, "outside the file"),
        (PE, "B", 0x51, "no PE signature"),
        (PE + 4, "H", 0xAA64, "machine is not AMD64"),
        (PE + 6, "H", 0, "section count"),
        (PE + 6, "H", 2, "SizeOfImage does not end"),
        (PE + 20, "H", 240, "SizeOfOptionalHeader"),
        (PE + 22, "H", 0x0220, "not an executable image"),
        (PE + 22, "H", 0x0223, "relocations stripped"),
        (PE + 22, "H", 0x2222, "a DLL"),
        (OPTIONAL, "H", 0x10B, "not PE32+"),
        (OPTIONAL + 16, "I", 0x3000, "entry point is not in"),
        (OPTIONAL + 16, "I", 0x1000 + len(TEXT), "entry point is not in"),
        (OPTIONAL + 24, "Q", 0x1000, "ImageBase"),
        (OPTIONAL + 32, "I", 0x800, "below a page differs"),
        (OPTIONAL + 36, "I", 0x300, "FileAlignment"),
        (OPTIONAL + 52, "I", 1, "Win32VersionValue"),
        (OPTIONAL + 56, "I", 0x5000, "SizeOfImage does not end"),
        (OPTIONAL + 60, "I", 0x100, "SizeOfHeaders"),
        (OPTIONAL + 68, "H", 3, "not an EFI application"),
        (OPTIONAL + 70, "H", 0x0101, "reserved DllCharacteristics"),
        (OPTIONAL + 70, "H", 0, "NX compatible"),
        (OPTIONAL + 104, "I", 1, "LoaderFlags"),
        (OPTIONAL + 112 + 8 * 5, "I", 0x1000, "data directory 5"),
        (TABLE + 12, "I", 0x1200, "address is not SectionAlignment"),
        (TABLE + 40 + 12, "I", 0x3000, "not adjacent"),
        (TABLE + 8, "I", 0, ".text: empty"),
        (TABLE + 16, "I", 0x1001, "raw data is not FileAlignment"),
        (TABLE + 24, "I", 1, "relocations or line numbers"),
        (TABLE + 20, "I", 0x2000, "file offset is not the RVA"),
        (TABLE + 80 + 16, "I", 0x2000, "out of the file"),
        (TABLE + 36, "I", 0xE0000020, "both written and executed"),
        (TABLE + 40 + 36, "I", 0x00000040, "not readable"),
        (0x1FE, "H", 0x55AA, "boot_flag"),
        (0x202, "B", 0x68, "no HdrS magic"),
        (0x206, "H", 0x020B, "version below 2.12"),
        (0x200, "B", 0xE9, "no short jump"),
        (0x201, "B", 0x60, "ends before its 2.12 fields"),
        (0x1F1, "B", 3, "does not start at the sections"),
        (0x1F1, "B", 200, "setup_sects passes"),
        (0x1F4, "I", 0x2FF, "syssize"),
        (0x211, "B", 0, "LOADED_HIGH"),
        (0x234, "B", 0, "not relocatable"),
        (0x235, "B", 13, "alignment disagree"),
        (0x236, "H", 0x000B, "xloadflags"),
        (0x238, "I", 0, "cmdline_size"),
        (0x248, "I", 4, "payload"),
        (0x258, "Q", 0x1000800, "pref_address"),
        (0x260, "I", 0x4FFF, "init_size"),
        (0x264, "I", 0x190, "handover"),
    ]
    failures += [refused(image, *case) for case in damage]

    # The PE headers moved over the setup header.
    CASES.note()
    moved = bytearray(image)
    headers = bytes(image[PE:TABLE + 120])
    moved[0x1C0:0x1C0 + len(headers)] = headers
    struct.pack_into("<I", moved, 0x3C, 0x1C0)
    if not any("overlap the setup header" in line
               for line in problems(bytes(moved))[0]):
        failures.append("PE headers over the setup header were accepted")

    CASES.note()
    if not problems(image[:0x200])[0]:
        failures.append("a truncated image was accepted")
    CASES.note()
    if not any("after the last section" in line
               for line in problems(image + b"\0" * 0x1000)[0]):
        failures.append("trailing bytes were accepted")

    text = Section("text", 0x1000, TEXT, len(TEXT))
    failures += [
        build_refused("takes 1 to 3", [], 0x1000),
        build_refused("unknown section kind",
                      [Section("wx", 0x1000, TEXT, 4096)], 0x1000),
        build_refused("two text sections",
                      [text, Section("text", 0x2000, TEXT, 4096)], 0x1000),
        build_refused("next free page",
                      [text, Section("data", 0x3000, DATA, 4096)], 0x1000),
        build_refused("next free page",
                      [Section("text", 0x2000, TEXT, 4096)], 0x2000),
        build_refused("file bytes in",
                      [Section("text", 0x1000, TEXT, 4)], 0x1000),
        build_refused("not in the text bytes", [text], 0x1000 + len(TEXT)),
        build_refused("reaches 2 GiB",
                      [text, Section("data", 0x2000, DATA, 1 << 31)], 0x1000),
        elf_refused("not a little-endian ELF64", b"MZ" + KERNEL[2:]),
        elf_refused("not an x86-64 executable",
                    KERNEL[:18] + b"\xb7\0" + KERNEL[20:]),
        elf_refused("both written and executed",
                    elf([(7, BASE, TEXT, len(TEXT))], BASE)),
        elf_refused("passes the end of the file", KERNEL[:-1]),
        elf_refused("no loadable segment", elf([], BASE)),
    ]

    bad = [line for line in failures if line]
    for line in bad:
        print(f"FAIL amd64-boot-image-controls: {line}", file=sys.stderr)
    if bad:
        return 1
    report_pass("amd64-boot-image-controls",
                f"{CASES.ran} cases: the built image passes, damaged images "
                "and unfit kernels are refused", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
