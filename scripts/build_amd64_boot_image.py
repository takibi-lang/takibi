#!/usr/bin/env python3
"""Build the AMD64 boot image from a linked kernel (GitHub issue #2671).

    build_amd64_boot_image.py <kernel.elf> <image>

The image is a PE32+ EFI application that also carries the Linux x86 setup
header, so that GRUB's `linux` command takes it (maintainer decision on
#2670). It is entered by the PE entry point only, with UEFI boot services
running. The 16-bit, 32-bit, 64-bit and EFI handover entries of the Linux
boot protocol are not offered: `xloadflags` and `handover_offset` are 0, and
the 16-bit entry stops the CPU.

Written from these documents, and from no code of Linux or another project:
  [PE]    Microsoft, "PE Format"
          https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
  [BOOT]  "The Linux/x86 Boot Protocol"
          https://docs.kernel.org/arch/x86/boot.html
scripts/buildcheck_amd64_boot_image.py reads the image back against the same
documents with its own constants.

The kernel is an ELF64 x86-64 executable whose PT_LOAD segments start at
page boundaries and follow each other with no page between them. A segment's
RVA is its address minus that of the first segment, plus one page for the
headers; the PE entry point is e_entry. File offset equals RVA, so the file
is also the flat image that the boot protocol's `syssize` describes. There
are no base relocations: the code at the entry point must run at whatever
address the loader chose.
"""

from __future__ import annotations

import struct
import sys
from dataclasses import dataclass
from pathlib import Path

PAGE = 0x1000
# The PE headers and the setup header take one page; the sections follow.
HEADER_BYTES = PAGE
SECTOR = 512
# [BOOT]: the protected-mode code starts at (setup_sects + 1) * 512.
SETUP_SECTS = HEADER_BYTES // SECTOR - 1
PE_OFFSET = 0x40
DATA_DIRECTORIES = 6
OPTIONAL_HEADER_BYTES = 112 + 8 * DATA_DIRECTORIES
SECTION_HEADER_BYTES = 40
SETUP_HEADER_START = 0x1F1
SETUP_HEADER_END = 0x268

# [PE]: section characteristics.
SCN_CODE = 0x00000020
SCN_INITIALIZED = 0x00000040
SCN_EXECUTE = 0x20000000
SCN_READ = 0x40000000
SCN_WRITE = 0x80000000
# No kind is both written and executed.
KINDS = {
    "text": (b".text", SCN_CODE | SCN_EXECUTE | SCN_READ),
    "rodata": (b".rodata", SCN_INITIALIZED | SCN_READ),
    "data": (b".data", SCN_INITIALIZED | SCN_READ | SCN_WRITE),
}


class ImageError(Exception):
    """The input cannot make an image."""


@dataclass(frozen=True)
class Section:
    kind: str
    rva: int
    data: bytes
    # Bytes in memory: the data, then zeros (the BSS).
    memory_bytes: int


def align_up(value: int, unit: int) -> int:
    return (value + unit - 1) // unit * unit


def build(sections: list[Section], entry_rva: int) -> bytes:
    """The image of these sections, or ImageError."""
    if not sections or len(sections) > 3:
        raise ImageError(f"{len(sections)} sections; the image takes 1 to 3")
    next_rva = HEADER_BYTES
    seen: set[str] = set()
    for section in sections:
        if section.kind not in KINDS:
            raise ImageError(f"unknown section kind {section.kind!r}")
        if section.kind in seen:
            raise ImageError(f"two {section.kind} sections")
        seen.add(section.kind)
        if section.rva != next_rva:
            raise ImageError(f"{section.kind} section at RVA {section.rva:#x}; "
                             f"the next free page is {next_rva:#x}")
        if section.memory_bytes <= 0 or len(section.data) > section.memory_bytes:
            raise ImageError(f"{section.kind} section: {len(section.data)} "
                             f"file bytes in {section.memory_bytes} memory bytes")
        next_rva = align_up(section.rva + section.memory_bytes, PAGE)
    image_bytes = next_rva
    if image_bytes >= 1 << 31:
        raise ImageError("the image reaches 2 GiB")
    if not any(s.kind == "text" and s.rva <= entry_rva < s.rva + len(s.data)
               for s in sections):
        raise ImageError(f"entry RVA {entry_rva:#x} is not in the text bytes")

    raw = [align_up(len(s.data), PAGE) for s in sections]
    file_bytes = max([HEADER_BYTES]
                     + [s.rva + size for s, size in zip(sections, raw)])
    image = bytearray(file_bytes)
    for section in sections:
        image[section.rva:section.rva + len(section.data)] = section.data

    def put(offset: int, form: str, *values: int | bytes) -> None:
        struct.pack_into("<" + form, image, offset, *values)

    def total(kind: str) -> int:
        return sum(size for s, size in zip(sections, raw) if s.kind == kind)

    # [PE]: the MS-DOS signature, the offset of the PE signature, the COFF
    # header. Characteristics: executable, large address aware, no debug data.
    put(0x00, "2s", b"MZ")
    put(0x3C, "I", PE_OFFSET)
    put(PE_OFFSET, "4sHHIIIHH", b"PE\0\0", 0x8664, len(sections), 0, 0, 0,
        OPTIONAL_HEADER_BYTES, 0x0002 | 0x0020 | 0x0200)
    optional = PE_OFFSET + 24
    put(optional, "HBBIIIII", 0x20B, 0, 0, total("text"),
        total("rodata") + total("data"),
        sum(s.memory_bytes - len(s.data) for s in sections
            if s.kind == "data"),
        entry_rva, sections[0].rva)
    # ImageBase 0, both alignments one page, no versions.
    put(optional + 24, "QII", 0, PAGE, PAGE)
    # SizeOfImage, SizeOfHeaders, CheckSum, EFI application, NX compatible.
    put(optional + 56, "IIIHH", image_bytes, HEADER_BYTES, 0, 10, 0x0100)
    put(optional + 108, "I", DATA_DIRECTORIES)
    table = optional + OPTIONAL_HEADER_BYTES
    for index, (section, size) in enumerate(zip(sections, raw)):
        name, characteristics = KINDS[section.kind]
        put(table + index * SECTION_HEADER_BYTES, "8sIIIIIIHHI", name,
            section.memory_bytes, section.rva, size,
            section.rva if size else 0, 0, 0, 0, 0, characteristics)

    # [BOOT]: the setup header. A field not written here is 0.
    put(0x1F1, "B", SETUP_SECTS)
    put(0x1F4, "I", (file_bytes - HEADER_BYTES + 15) // 16)
    put(0x1FE, "H", 0xAA55)
    # A short jump to the end of the header: its operand also states where
    # the header ends.
    put(0x200, "BB", 0xEB, SETUP_HEADER_END - 0x202)
    put(0x202, "4sH", b"HdrS", 0x020C)
    put(0x211, "B", 0x01)              # loadflags: LOADED_HIGH
    put(0x214, "I", 0x100000)          # code32_start
    put(0x22C, "I", 0x7FFFFFFF)        # initrd_addr_max
    put(0x230, "IBB", PAGE, 1, 12)     # kernel/minimum alignment, relocatable
    put(0x236, "H", 0)                 # xloadflags: no other entry
    put(0x238, "I", 2047)              # cmdline_size
    put(0x258, "Q", 0x1000000)         # pref_address
    put(0x260, "I", image_bytes)       # init_size
    # The 16-bit entry runs on here: cli, hlt, jump back to the hlt.
    put(SETUP_HEADER_END, "4B", 0xFA, 0xF4, 0xEB, 0xFD)
    return bytes(image)


def elf_sections(elf: bytes) -> tuple[list[Section], int]:
    """(sections, entry RVA) of a linked ELF64 x86-64 executable."""
    if len(elf) < 64 or elf[:6] != b"\x7fELF\x02\x01":
        raise ImageError("not a little-endian ELF64 file")
    (kind, machine, _, entry, phoff, _, _, _, phentsize, phnum) = \
        struct.unpack_from("<HHIQQQIHHH", elf, 16)
    if kind != 2 or machine != 62:
        raise ImageError("not an x86-64 executable")
    if phentsize != 56 or phoff + phnum * phentsize > len(elf):
        raise ImageError("no program header table")
    loads = []
    for index in range(phnum):
        (ptype, flags, offset, vaddr, _, filesz, memsz, _) = \
            struct.unpack_from("<IIQQQQQQ", elf, phoff + index * phentsize)
        if ptype != 1 or memsz == 0:
            continue
        if offset + filesz > len(elf) or filesz > memsz:
            raise ImageError("a segment passes the end of the file")
        if flags & 1 and flags & 2:
            raise ImageError("a segment is both written and executed")
        name = "text" if flags & 1 else "data" if flags & 2 else "rodata"
        loads.append((vaddr, name, elf[offset:offset + filesz], memsz))
    if not loads:
        raise ImageError("no loadable segment")
    loads.sort(key=lambda load: load[0])
    base = loads[0][0] - HEADER_BYTES
    sections = [Section(name, vaddr - base, data, memsz)
                for vaddr, name, data, memsz in loads]
    return sections, entry - base


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: build_amd64_boot_image.py <kernel.elf> <image>",
              file=sys.stderr)
        return 2
    try:
        sections, entry = elf_sections(Path(argv[1]).read_bytes())
        image = build(sections, entry)
    except (ImageError, OSError) as error:
        print(f"FAIL amd64-boot-image: {argv[1]}: {error}", file=sys.stderr)
        return 1
    Path(argv[2]).write_bytes(image)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
