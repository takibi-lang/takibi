#!/usr/bin/env python3
"""Compare the extracted HTTPd fixture ELFs to the compiled boot expectations."""

import argparse
import json
from pathlib import Path
import subprocess
import sys

from pass_line import report_pass


FIELDS = ("entry", "loads", "extent")


def read_elf(path, *options):
    result = subprocess.run(
        ["llvm-readelf-19", "--elf-output-style=JSON", *options, str(path)],
        capture_output=True, text=True,
    )
    if result.returncode or result.stderr:
        raise ValueError(f"cannot read ELF {path}: {result.stderr.strip()}")
    image, = json.loads(result.stdout)
    if image["FileSummary"]["Format"] != "elf64-littleaarch64":
        raise ValueError(f"{path}: expected a little-endian AArch64 ELF64 image")
    return image


def measure(path):
    image = read_elf(path, "--file-header", "--program-headers")
    header = image["ElfHeader"]
    if header["Type"] != "SharedObject (0x3)":
        raise ValueError(f"{path}: expected an ET_DYN fixture ELF")
    loads = [item["ProgramHeader"] for item in image["ProgramHeaders"]
             if item["ProgramHeader"]["Type"]["Name"] == "PT_LOAD"]
    if not loads:
        raise ValueError(f"{path}: ELF has no PT_LOAD segments")
    length = path.stat().st_size
    for segment in loads:
        if (segment["FileSize"] > segment["MemSize"]
                or segment["Offset"] + segment["FileSize"] > length):
            raise ValueError(f"{path}: PT_LOAD file extent exceeds its segment or file")
    extent = max(segment["VirtualAddress"] + segment["MemSize"] for segment in loads)
    if not 0 <= header["Entry"] < extent < 2**64:
        raise ValueError(f"{path}: ELF entry or load extent is out of range")
    return dict(zip(FIELDS, (header["Entry"], len(loads), extent)))


def read_expectations(path):
    image = read_elf(path, "--file-header", "--sections", "--symbols")
    if image["ElfHeader"]["Type"] != "Relocatable (0x1)":
        raise ValueError(f"{path}: expected a relocatable constants object")
    sections = {item["Section"]["Index"]: item["Section"] for item in image["Sections"]}
    data = path.read_bytes()
    result = {}
    for role in ("busybox", "musl"):
        shape = {}
        for field in FIELDS:
            name = f"HTTPD_{role.upper()}_{field.upper()}"
            matches = [item["Symbol"] for item in image["Symbols"]
                       if item["Symbol"]["Name"]["Name"] == name]
            if len(matches) != 1:
                raise ValueError(f"{path}: expected exactly one {name}")
            symbol = matches[0]
            section = sections[symbol["Section"]["Value"]]
            value_offset = symbol["Value"]
            start = section["Offset"] + value_offset
            if (symbol["Type"]["Name"] != "Object" or symbol["Size"] != 8
                    or section["Type"]["Name"] != "SHT_PROGBITS"
                    or section["Flags"]["Value"] & 1
                    or not 0 <= value_offset <= section["Size"] - 8
                    or not 0 <= start <= len(data) - 8):
                raise ValueError(f"{path}: {name} must be a file-backed read-only u64 object")
            shape[field] = int.from_bytes(data[start:start + 8], "little")
        result[role] = shape
    return result


def describe(shape):
    return f"entry={shape['entry']:#x}, loads={shape['loads']}, extent={shape['extent']:#x}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("expectations", "busybox", "musl"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    try:
        expected = read_expectations(args.expectations)
        measured = {}
        for role, path in (("busybox", args.busybox), ("musl", args.musl)):
            actual = measure(path)
            shape = expected[role]
            if actual != shape:
                raise ValueError(f"{role} {path}: fixture shape differs: expected "
                                 f"{describe(shape)}; actual {describe(actual)}")
            measured[role] = actual
    except (OSError, ValueError, TypeError, KeyError) as error:
        print(f"FAIL httpd-elf-shapes: {error}", file=sys.stderr)
        return 1
    report_pass("httpd-elf-shapes", "extracted ELFs match the compiled boot expectations",
                images=len(measured))
    return 0


if __name__ == "__main__":
    sys.exit(main())
