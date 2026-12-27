#!/usr/bin/env python3
"""Write the ACPI tables linux_user/acpi reads (GitHub issue #2672).

The image is a piece of "physical memory" that starts at BASE: an RSDP, an
XSDT and the tables it names, at the offsets below, which the test repeats.
The tables are written here from the ACPI layouts, with made-up contents; no
machine's dump is copied. struct format strings spell the layouts a second
time, apart from the Takibi structs of kernel/boot/acpi.tkb, so that a wrong
field offset there shows in the test's output.

Usage: make_acpi_fixture.py OUTPUT
"""

import struct
import sys

BASE = 0x7FE00000
IMAGE_BYTES = 1536

RSDP = 0x000
XSDT = 0x040
FADT = 0x100
MADT = 0x280
MCFG = 0x400
HPET = 0x480
SSDT = 0x500


def checksum(data):
    return (-sum(data)) & 0xFF


def table(signature, revision, body):
    header = struct.pack("<4sIBB6s8sI4sI", signature, 36 + len(body), revision,
                         0, b"TKBTST", b"ACPITEST", 1, b"TKB ", 1)
    data = bytearray(header + body)
    data[9] = checksum(data)
    return data


def rsdp():
    data = bytearray(struct.pack("<8sB6sBIIQB3x", b"RSD PTR ", 0, b"TKBTST", 2,
                                 0, 36, BASE + XSDT, 0))
    data[8] = checksum(data[:20])
    data[32] = checksum(data)
    return data


def xsdt():
    # MADT is named twice: the second is a duplicate. One entry is empty.
    offsets = [FADT, MADT, SSDT, MCFG, HPET, None, MADT]
    body = b"".join(struct.pack("<Q", 0 if at is None else BASE + at)
                    for at in offsets)
    return table(b"XSDT", 1, body)


def gas(space, address):
    return struct.pack("<BBBBQ", space, 16, 0, 0, address)


def fadt():
    body = bytearray(276 - 36)

    def put(offset, fmt, *values):
        struct.pack_into("<" + fmt, body, offset - 36, *values)

    put(40, "I", BASE + 0xF00)             # DSDT
    put(46, "H", 9)                        # SCI_INT
    put(56, "I", 0x600)                    # PM1a_EVT_BLK
    put(64, "I", 0x604)                    # PM1a_CNT_BLK
    put(68, "I", 0x608)                    # PM1b_CNT_BLK
    put(112, "I", 1 << 10)                 # Flags: RESET_REG_SUP
    put(116, "12s", gas(1, 0xCF9))         # RESET_REG
    put(128, "B", 0x0F)                    # RESET_VALUE
    put(140, "Q", 0x100000000 + BASE + 0xF00)  # X_DSDT, preferred
    put(172, "12s", gas(1, 0x1804))        # X_PM1a_CNT_BLK, preferred
    # X_PM1b_CNT_BLK stays zero: the port of byte 68 stands.
    return table(b"FACP", 6, bytes(body))


def local_apic(processor, apic_id, flags):
    return struct.pack("<BBBBI", 0, 8, processor, apic_id, flags)


def x2apic(apic_id, flags, processor):
    return struct.pack("<BBHIII", 9, 16, 0, apic_id, flags, processor)


def override(source, line, flags):
    return struct.pack("<BBBBIH", 2, 10, 0, source, line, flags)


def madt():
    entries = [
        local_apic(0, 0, 1),
        local_apic(1, 1, 1),
        local_apic(2, 2, 0),        # disabled
        local_apic(3, 3, 2),        # only online capable
        local_apic(4, 0xFF, 1),     # names no one CPU
        struct.pack("<BBBBII", 1, 12, 0, 0, 0xFEC00000, 0),  # I/O APIC
        override(0, 2, 0),          # conforms to the bus
        override(5, 5, 0x0D),       # level, active high
        override(9, 9, 0x0F),       # level, active low
        override(10, 21, 0x0A),     # both reserved
        override(16, 16, 0x0F),     # not an ISA line
        struct.pack("<BBBHB", 4, 6, 0xFF, 0, 1),             # local APIC NMI
        struct.pack("<BBH", 0x80, 4, 0),                     # OEM entry
        x2apic(256, 1, 5),
        x2apic(1, 1, 1),            # listed already
        x2apic(512, 0, 6),          # disabled
        struct.pack("<BBHQ", 5, 12, 0, 0xFEE10000),  # local APIC address
    ]
    return table(b"APIC", 5,
                 struct.pack("<II", 0xFEE00000, 1) + b"".join(entries))


def mcfg():
    body = bytes(8)
    body += struct.pack("<QHBBI", 0xB0000000, 0, 0, 255, 0)
    body += struct.pack("<QHBBI", 0x4000000000, 1, 0, 31, 0)
    return table(b"MCFG", 1, body)


def hpet():
    body = struct.pack("<I12sBHB", 0x8086A201, gas(0, 0xFED00000), 0, 0x37EE, 0)
    return table(b"HPET", 1, body)


def ssdt():
    # Never read: its checksum is left wrong.
    data = table(b"SSDT", 2, b"\x10\x20\x30\x40")
    data[9] ^= 0xFF
    return data


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: make_acpi_fixture.py OUTPUT")
    image = bytearray(IMAGE_BYTES)
    for at, data in ((RSDP, rsdp()), (XSDT, xsdt()), (FADT, fadt()),
                     (MADT, madt()), (MCFG, mcfg()), (HPET, hpet()),
                     (SSDT, ssdt())):
        assert not any(image[at:at + len(data)]), "tables overlap"
        image[at:at + len(data)] = data
    with open(sys.argv[1], "wb") as out:
        out.write(image)


if __name__ == "__main__":
    main()
