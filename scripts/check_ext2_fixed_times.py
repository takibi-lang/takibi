#!/usr/bin/env python3
"""Self-test for scripts/ext2_fixed_times.py (GitHub issue #890).

The image build runs ext2_fixed_times.py last so two builds of the same
inputs are byte-identical; `make kernel-image-repro-check` proves that on
the real images. This fast member proves the rewriter itself on a synthetic
one-group image: inodes stamped by different builders (clock, uid, gid and
umask) converge to the same bytes, the root and allocated non-reserved inodes
are pinned, and free and reserved inodes are left alone. Its control: a
different epoch gives different bytes, so the convergence is not the rewriter
erasing everything.

GitHub issue #2994: it also reads the Makefile and refuses an image recipe
that writes to its image after the rewriter, or never runs it. No lane builds
every image, so reading the images cannot show this.

Exit code only (0 = pass, 1 = fail).
"""

import pathlib
import re
import struct
import sys

from ext2_fixed_times import OWNER_FIELDS, pin_inodes
from pass_line import report_pass

MAKEFILE = pathlib.Path(__file__).resolve().parent.parent / "Makefile"
WRITES_IMAGE = re.compile(r"(?<![\w-])(mke2fs|e2cp|e2mkdir|debugfs -w)(?![\w-])")
PIN_COMMAND = "python3 scripts/ext2_fixed_times.py "

BLOCK = 1024
INODES = 32
INODE_SIZE = 128
BITMAP_BLOCK = 3
TABLE_BLOCK = 4
ALLOCATED = (1, 2, 11, 12)
FREE = 13


def image(clock, owner=0, mask=0o022):
    data = bytearray(BLOCK * (TABLE_BLOCK + INODES * INODE_SIZE // BLOCK))
    sb = 1024
    struct.pack_into("<I", data, sb + 0, INODES)
    struct.pack_into("<I", data, sb + 20, 1)            # first data block
    struct.pack_into("<I", data, sb + 40, INODES)       # inodes per group
    struct.pack_into("<H", data, sb + 56, 0xEF53)
    struct.pack_into("<I", data, sb + 76, 1)            # dynamic revision
    struct.pack_into("<I", data, sb + 84, 11)           # first inode
    struct.pack_into("<H", data, sb + 88, INODE_SIZE)
    gd = 2 * BLOCK
    struct.pack_into("<I", data, gd + 4, BITMAP_BLOCK)
    struct.pack_into("<I", data, gd + 8, TABLE_BLOCK)
    for number in ALLOCATED:
        index = number - 1
        data[BITMAP_BLOCK * BLOCK + index // 8] |= 1 << (index % 8)
    for number in (*ALLOCATED, FREE):
        inode = TABLE_BLOCK * BLOCK + (number - 1) * INODE_SIZE
        for field in (8, 12, 16):
            stamp = clock + number if number in (2, 11, 12) else 5 + number
            struct.pack_into("<I", data, inode + field, stamp)
        for field in OWNER_FIELDS:
            struct.pack_into("<H", data, inode + field, owner)
        struct.pack_into("<H", data, inode, initial_mode(number, mask))
    return data


def initial_mode(number, mask):
    """The root is a directory, 12 an e2cp file, 11 an executable."""
    return {2: 0o040755, 11: 0o100755}.get(number, 0o100000 | 0o666 & ~mask)


def mode_of(data, number):
    inode = TABLE_BLOCK * BLOCK + (number - 1) * INODE_SIZE
    return struct.unpack_from("<H", data, inode)[0]


def owners(data, number):
    inode = TABLE_BLOCK * BLOCK + (number - 1) * INODE_SIZE
    return [struct.unpack_from("<H", data, inode + f)[0] for f in OWNER_FIELDS]


def times(data, number):
    inode = TABLE_BLOCK * BLOCK + (number - 1) * INODE_SIZE
    return [struct.unpack_from("<I", data, inode + f)[0] for f in (8, 12, 16)]


def self_test():
    first = image(1_800_000_000, owner=1000, mask=0o022)
    second = image(1_800_000_777, owner=1001, mask=0o077)
    assert first != second
    touched = pin_inodes(first, 1_700_000_000)
    pin_inodes(second, 1_700_000_000)
    # The free and reserved inodes keep each builder's values.
    for number in (1, FREE):
        start = TABLE_BLOCK * BLOCK + (number - 1) * INODE_SIZE
        assert owners(second, number) == [1001] * 4, "unpinned inode rewritten"
        second[start:start + INODE_SIZE] = first[start:start + INODE_SIZE]
    assert first == second, "images of different builders differ"
    for number in (2, 11, 12):
        assert owners(first, number) == [0] * 4, "owner kept"
    assert [mode_of(first, n) for n in (2, 11, 12)] == [
        0o040755, 0o100755, 0o100644], "modes"
    assert touched == [2, 11, 12], touched
    assert times(first, 2) == [1_700_000_000] * 3
    assert times(first, 1) == [6] * 3, "reserved inode rewritten"
    assert times(first, FREE) == [5 + FREE] * 3, "free inode"
    control = image(1_800_000_000, owner=1000)
    pin_inodes(control, 1_700_000_001)
    assert control != first, "control: a different epoch gave the same bytes"
    try:
        pin_inodes(bytearray(4096), 1)
    except ValueError:
        return len(touched)
    raise AssertionError("a zeroed image was accepted")


def recipes(text):
    """(target line, recipe command lines) for each rule of a makefile."""
    head, commands = "", []
    for line in text.splitlines():
        if line.startswith("\t"):
            if not line.lstrip().startswith(("#", "@#")):
                commands.append(line)
        elif line and not line.startswith("#"):
            yield head, commands
            head, commands = line, []
    yield head, commands


def unpinned(text):
    """Return (image recipes seen, heads of those that end unpinned)."""
    seen, bad = 0, []
    for head, commands in recipes(text):
        writes = [i for i, c in enumerate(commands) if WRITES_IMAGE.search(c)]
        if not writes:
            continue
        seen += 1
        if not any(PIN_COMMAND in c for c in commands[writes[-1] + 1:]):
            bad.append(head.split(":")[0])
    return seen, bad


def check_recipes():
    pin = "\t" + PIN_COMMAND + "$@ 1\n"
    planted = ("good: dep\n\tmke2fs $@\n# note\n\te2cp a $@:/a\n" + pin
               + "late: dep\n" + pin + "\te2cp a $@:/a\n"
               + "never: dep\n\tdebugfs -w -R 'write a b' $@\n")
    assert unpinned(planted) == (3, ["late", "never"]), unpinned(planted)
    seen, bad = unpinned(MAKEFILE.read_text())
    if bad:
        print("FAIL ext2-fixed-times: these image recipes write to the image"
              " and do not run ext2_fixed_times.py afterwards, so the image"
              " keeps the builder's uid, umask and clock: " + " ".join(bad),
              file=sys.stderr)
        raise SystemExit(1)
    return seen


def main():
    touched = self_test()
    seen = check_recipes()
    report_pass("ext2-fixed-times",
                "builders converge; reserved and free inodes kept; control"
                " epoch differs; every image recipe pins last",
                inodes=touched, recipes=seen)
    return 0


if __name__ == "__main__":
    sys.exit(main())
