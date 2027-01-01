#!/usr/bin/env python3
"""Judge an AMD64 boot image against its two formats (GitHub issue #2671).

    buildcheck_amd64_boot_image.py <image>

The image must be a PE32+ EFI application and carry the setup header of the
Linux x86 boot protocol (maintainer decision on #2670). The rules are read
from the documents, not from the builder
(scripts/build_amd64_boot_image.py), and share no constant with it:
  [PE]    Microsoft, "PE Format"
          https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
  [BOOT]  "The Linux/x86 Boot Protocol"
          https://docs.kernel.org/arch/x86/boot.html
A rule marked [ours] is a choice of this kernel: it is entered by the PE
entry point alone, and no page of the image is both written and executed.

What passes here has not been started by any firmware or boot loader.
"""

from __future__ import annotations

import struct
import sys
from pathlib import Path

from pass_line import report_pass


def problems(image: bytes) -> tuple[list[str], int]:
    """(broken rules, sections read)."""
    if len(image) < 0x270:
        return ["the file is shorter than the two headers"], 0
    found: list[str] = []

    def need(holds: bool, rule: str) -> None:
        if not holds:
            found.append(rule)

    def get(form: str, offset: int) -> int:
        return struct.unpack_from("<" + form, image, offset)[0]

    def power_of_two(value: int) -> bool:
        return value > 0 and value & (value - 1) == 0

    # [PE] "MS-DOS Stub", "Signature", "COFF File Header".
    need(image[0:2] == b"MZ", "[PE] no MZ signature")
    pe = get("I", 0x3C)
    if pe < 0x40 or pe + 24 + 112 > len(image):
        return found + ["[PE] the PE header offset is outside the file"], 0
    need(image[pe:pe + 4] == b"PE\0\0", "[PE] no PE signature")
    need(get("H", pe + 4) == 0x8664, "[PE] machine is not AMD64")
    count = get("H", pe + 6)
    need(1 <= count <= 96, "[PE] section count outside 1..96")
    optional_bytes = get("H", pe + 20)
    flags = get("H", pe + 22)
    need(flags & 0x0002, "[PE] not an executable image")
    need(not flags & 0x0001,
         "[PE] relocations stripped: the image would load at ImageBase only")
    need(not flags & 0x2000, "[PE] a DLL")

    # [PE] "Optional Header".
    optional = pe + 24
    need(get("H", optional) == 0x20B, "[PE] not PE32+")
    directories = get("I", optional + 108)
    need(directories <= 16 and optional_bytes == 112 + 8 * directories,
         "[PE] SizeOfOptionalHeader does not match the data directories")
    table = optional + optional_bytes
    table_end = table + 40 * count
    if directories > 16 or count > 96 or table_end > len(image):
        return found + ["[PE] the headers pass the end of the file"], 0
    entry = get("I", optional + 16)
    image_base = get("Q", optional + 24)
    section_alignment = get("I", optional + 32)
    file_alignment = get("I", optional + 36)
    image_bytes = get("I", optional + 56)
    header_bytes = get("I", optional + 60)
    need(image_base % 0x10000 == 0, "[PE] ImageBase is not 64 KiB aligned")
    need(power_of_two(file_alignment) and 512 <= file_alignment <= 0x10000,
         "[PE] FileAlignment")
    need(power_of_two(section_alignment)
         and section_alignment >= file_alignment, "[PE] SectionAlignment")
    if not file_alignment or not section_alignment:
        return found, 0
    need(section_alignment >= 0x1000 or section_alignment == file_alignment,
         "[PE] SectionAlignment below a page differs from FileAlignment")
    need(get("I", optional + 52) == 0, "[PE] Win32VersionValue is not 0")
    need(get("I", optional + 104) == 0, "[PE] LoaderFlags is not 0")
    need(get("H", optional + 68) == 10, "[PE] not an EFI application")
    characteristics = get("H", optional + 70)
    need(not characteristics & 0x000F, "[PE] reserved DllCharacteristics bit")
    need(characteristics & 0x0100, "[ours] not marked NX compatible")
    for index in range(directories):
        need(get("Q", optional + 112 + 8 * index) == 0,
             f"[ours] data directory {index} is not empty")
    need(header_bytes % file_alignment == 0 and table_end <= header_bytes
         <= len(image), "[PE] SizeOfHeaders")

    # [PE] "Section Table".
    next_address = None
    raw_end = header_bytes
    entry_inside = False
    for index in range(count):
        at = table + 40 * index
        name = image[at:at + 8].rstrip(b"\0").decode("ascii", "replace")
        (size, address, raw_size, raw, relocations, lines, relocation_count,
         line_count, kind) = struct.unpack_from("<IIIIIIHHI", image, at + 8)
        need(address % section_alignment == 0,
             f"[PE] {name}: address is not SectionAlignment aligned")
        if next_address is None:
            need(address >= header_bytes, f"[PE] {name}: overlaps the headers")
        else:
            need(address == next_address,
                 f"[PE] {name}: not adjacent to the section before it")
        next_address = (address + size + section_alignment - 1) \
            // section_alignment * section_alignment
        need(size > 0, f"[PE] {name}: empty")
        need(raw_size % file_alignment == 0 and raw % file_alignment == 0,
             f"[PE] {name}: raw data is not FileAlignment aligned")
        need(relocations == lines == relocation_count == line_count == 0,
             f"[PE] {name}: relocations or line numbers in an image")
        if raw_size:
            need(raw >= raw_end and raw + raw_size <= len(image),
                 f"[PE] {name}: raw data out of order or out of the file")
            need(raw == address, f"[ours] {name}: file offset is not the RVA")
            raw_end = raw + raw_size
        else:
            need(raw == 0, f"[PE] {name}: a pointer to no raw data")
        need(not (kind & 0x20000000 and kind & 0x80000000),
             f"[ours] {name}: both written and executed")
        need(kind & 0x40000000, f"[ours] {name}: not readable")
        if kind & 0x20000000 and address <= entry < address + min(size,
                                                                  raw_size):
            entry_inside = True
    need(next_address == image_bytes,
         "[PE] SizeOfImage does not end at the last section")
    need(entry_inside,
         "[PE] the entry point is not in the bytes of an executable section")
    need(raw_end == len(image), "[ours] bytes after the last section")

    # [BOOT] "The Real-Mode Kernel Header".
    need(get("H", 0x1FE) == 0xAA55, "[BOOT] boot_flag")
    need(image[0x202:0x206] == b"HdrS", "[BOOT] no HdrS magic")
    version = get("H", 0x206)
    need(version >= 0x020C, "[BOOT] version below 2.12 has no xloadflags")
    need(image[0x200] == 0xEB, "[BOOT] no short jump at 0x200")
    header_end = 0x202 + image[0x201]
    need(header_end >= 0x268, "[BOOT] the header ends before its 2.12 fields")
    setup_sects = image[0x1F1] or 4
    protected = (setup_sects + 1) * 512
    need(protected <= len(image), "[BOOT] setup_sects passes the file")
    need(protected == header_bytes,
         "[ours] the protected-mode code does not start at the sections")
    need(get("I", 0x1F4) == (len(image) - protected + 15) // 16,
         "[BOOT] syssize is not the protected-mode code in paragraphs")
    need(image[0x211] & 0x01, "[BOOT] LOADED_HIGH is clear")
    alignment = get("I", 0x230)
    need(image[0x234] != 0, "[BOOT] not relocatable")
    need(power_of_two(alignment) and alignment >= 1 << image[0x235],
         "[BOOT] kernel_alignment and min_alignment disagree")
    need(get("H", 0x236) == 0,
         "[ours] xloadflags offers an entry the kernel does not have")
    need(get("I", 0x264) == 0, "[ours] an EFI handover entry")
    need(get("I", 0x238) > 0, "[BOOT] cmdline_size is 0")
    need(get("I", 0x248) == 0 and get("I", 0x24C) == 0,
         "[ours] a payload the image does not have")
    preferred = get("Q", 0x258)
    need(power_of_two(alignment) and preferred % alignment == 0,
         "[BOOT] pref_address is not kernel_alignment aligned")
    need(get("I", 0x260) >= image_bytes - header_bytes,
         "[BOOT] init_size is smaller than the image in memory")

    # [ours] The two headers share the file and must not overlap.
    need(table_end <= 0x1F1 or pe >= header_end + 4,
         "[ours] the PE headers overlap the setup header")
    return found, count


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: buildcheck_amd64_boot_image.py <image>",
              file=sys.stderr)
        return 2
    image = Path(argv[1]).read_bytes()
    found, sections = problems(image)
    for rule in found:
        print(f"FAIL amd64-boot-image: {argv[1]}: {rule}", file=sys.stderr)
    if found:
        return 1
    report_pass("amd64-boot-image",
                f"{argv[1]}: {len(image)} bytes, {sections} sections, a PE32+ "
                "EFI application with the Linux setup header (format only)",
                sections=sections)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
