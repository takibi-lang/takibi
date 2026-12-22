#!/usr/bin/env python3
"""Select a reverted race-window control in a copy of the test kernel (#1802).

usage: patch_reverted_control.py SOURCE_ELF OUTPUT_ELF CONTROL

CONTROL is 830-core0, 1194-no-pan or 2181-unlocked, or race:WINDOW[,WINDOW...] for windows
of the shared armed race kernel (kernel-race-shared-armed.elf, #1802 slices
4 and 5), whose word test_race_window is a bitmask of the windows armed. The test root's data word
test_reverted_control (kernel/kernel/reverted_control.tkb) is found through
the ELF symbol table and its file-backed bytes are rewritten in OUTPUT_ELF.
Nothing else changes: the output differs from SOURCE_ELF in that one word.
The word must hold REVERTED_CONTROL_NONE before the patch, so a stale or
foreign image is refused rather than silently mis-selected.
"""

from pathlib import Path
import struct
import sys

SYMBOL = b"test_reverted_control"
NONE = 0x18020000
# 2181-unlocked is read only by the shared armed race kernel, in window 2181.
CONTROLS = {"830-core0": 1, "1194-no-pan": 2, "2181-unlocked": 3}


def word_offset(data: bytes, symbol: bytes = SYMBOL) -> int:
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise SystemExit("patch-reverted-control: not a little-endian ELF64")
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize)
                for i in range(shnum)]
    for section in sections:
        if section[1] != 2:  # SHT_SYMTAB
            continue
        strtab = sections[section[6]]
        for at in range(section[4], section[4] + section[5], 24):
            name, info, _, shndx, value, size = struct.unpack_from(
                "<IBBHQQ", data, at)
            start = strtab[4] + name
            if data[start:data.index(b"\0", start)] != symbol:
                continue
            if size != 8:
                raise SystemExit("patch-reverted-control: the word is not 8 bytes")
            home = sections[shndx]
            if home[1] != 1:  # SHT_PROGBITS
                raise SystemExit("patch-reverted-control: the word is not file-backed")
            return home[4] + value - home[3]
    raise SystemExit(f"patch-reverted-control: no {symbol.decode()} symbol "
                     "(a production image has none)")


def main() -> int:
    if len(sys.argv) != 4:
        raise SystemExit(__doc__.strip().splitlines()[2])
    control = sys.argv[3]
    if control.startswith("race:"):
        from build_qemu_race_window import SHARED_ARMED, shared_bit
        windows = control[5:].split(",")
        if len(set(windows)) != len(windows):
            raise SystemExit("patch-reverted-control: a window is named twice")
        value = 0
        for window in windows:
            if window not in SHARED_ARMED:
                raise SystemExit(f"patch-reverted-control: {window} is not a "
                                 "shared armed window")
            value |= shared_bit(window)
        symbol = b"test_race_window"
    elif control in CONTROLS:
        symbol, value = SYMBOL, CONTROLS[control]
    else:
        raise SystemExit(__doc__.strip().splitlines()[2])
    source, output = Path(sys.argv[1]), Path(sys.argv[2])
    data = bytearray(source.read_bytes())
    offset = word_offset(bytes(data), symbol)
    current, = struct.unpack_from("<Q", data, offset)
    if current != NONE:
        raise SystemExit(f"patch-reverted-control: the word holds {current:#x}, "
                         f"not REVERTED_CONTROL_NONE {NONE:#x}")
    struct.pack_into("<Q", data, offset, value)
    output.write_bytes(bytes(data))
    # GitHub issue #1949: the stale-kernel guard walks recorded inputs; the
    # patched copy's only input is the kernel it was copied from.
    Path(str(output) + ".inputs").write_text(f"{source.resolve()}\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
