#!/usr/bin/env python3
"""Slides for the framebuffer (GitHub issue #1628): PNG pictures to the
slide file that kernel/lib/slide_deck.tkb reads.

slides.py convert [--size WxH] [--depth N] [--reduce] OUT.tks PNG...
                                              one slide per PNG, in order
slides.py test-pngs DIR                       write our three test slides
slides.py test-deck OUT.tks                   the same three, converted
slides.py render DECK.tks NUMBER OUT.ppm      slide NUMBER (from 1) as a PPM
slides.py self-test

The file, every number a little-endian u32:

    0x00  magic "TKSL"
    0x04  version, 1
    0x08  slide count, 1..64
    0x0C  width in pixels, 1..4096
    0x10  height in lines, 1..4096
    0x14  stride: bytes from one line to the next, at most 2048
    0x18  depth: bits a pixel, 1 or 4
    0x1C  total bytes of the file, this header included
    0x20  the slides, one after another, each a palette of 2^depth words
          (0x00RRGGBB) and then stride * height bytes of pixels, the
          leftmost pixel of a byte in its lowest bits (at 4 bits,
          FB_FORMAT_INDEXED4_LE)

All slides of a file have one shape, by default 640x480 at 4 bits, what the
framebuffer has now; the viewer refuses a file whose shape is not the
framebuffer's. The order of pixels in a byte at 1 bit is this file's choice:
no hardware has that format yet (takibi-hardware #48).

Same input, same bytes: a slide's palette is its colours in ascending
0xRRGGBB order, unused entries 0. A picture with more colours than the depth
has is refused unless --reduce is given; that is a median cut whose ties are
broken by colour value. Only what a slide needs of PNG is read: not
interlaced, at most 8 bits a sample, no transparent pixel, exactly the size
asked for. The rest is refused by name, never drawn approximately.

The test slides' letters are the bitmap in GLYPHS below, drawn for this
file, so no font file is involved.
"""
import os
import struct
import sys
import tempfile
import zlib
from collections import namedtuple

MAGIC = b"TKSL"
VERSION = 1
MAX_SLIDES = 64
MAX_SIDE, MAX_STRIDE = 4096, 2048
HEADER_BYTES = 32


class Shape(namedtuple("Shape", "width height depth")):
    @property
    def colours(self):
        return 1 << self.depth

    @property
    def stride(self):
        return (self.width * self.depth + 7) // 8

    @property
    def slide_bytes(self):
        return 4 * self.colours + self.stride * self.height


# The framebuffer today (fb_contract.tkb's stage 1), and the test slides.
STAGE1 = Shape(640, 480, 4)
WIDTH, HEIGHT = STAGE1.width, STAGE1.height
Deck = namedtuple("Deck", "shape slides")  # slides: (palette, pixel bytes)
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


class SlideError(Exception):
    pass


def checked_shape(shape):
    if shape.depth not in (1, 4) or not 1 <= shape.width <= MAX_SIDE or \
            not 1 <= shape.height <= MAX_SIDE or shape.stride > MAX_STRIDE:
        raise SlideError("%dx%d at %d bits is not a slide's shape" % shape)
    return shape


# ---- PNG ----

def png_chunks(data, name):
    if data[:8] != PNG_SIGNATURE:
        raise SlideError("%s: not a PNG" % name)
    at = 8
    while True:
        if len(data) - at < 12:
            raise SlideError("%s: truncated PNG" % name)
        size, kind = struct.unpack(">I4s", data[at:at + 8])
        if size > len(data) - at - 12:
            raise SlideError("%s: truncated PNG" % name)
        body = data[at + 8:at + 8 + size]
        crc, = struct.unpack(">I", data[at + 8 + size:at + 12 + size])
        if zlib.crc32(kind + body) != crc:
            raise SlideError("%s: bad CRC in %r" % (name, kind))
        yield kind, body
        if kind == b"IEND":
            return
        at += 12 + size


def unfilter(raw, line, height, step, name):
    if len(raw) != (line + 1) * height:
        raise SlideError("%s: %d bytes of pixels, expected %d"
                         % (name, len(raw), (line + 1) * height))
    rows, above = [], bytearray(line)
    for y in range(height):
        start = y * (line + 1)
        kind = raw[start]
        row = bytearray(raw[start + 1:start + 1 + line])
        if kind == 1:
            for i in range(step, line):
                row[i] = (row[i] + row[i - step]) & 255
        elif kind == 2:
            for i in range(line):
                row[i] = (row[i] + above[i]) & 255
        elif kind == 3:
            for i in range(line):
                left = row[i - step] if i >= step else 0
                row[i] = (row[i] + (left + above[i]) // 2) & 255
        elif kind == 4:
            for i in range(line):
                a = row[i - step] if i >= step else 0
                b = above[i]
                c = above[i - step] if i >= step else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                near = a if pa <= pb and pa <= pc else b if pb <= pc else c
                row[i] = (row[i] + near) & 255
        elif kind != 0:
            raise SlideError("%s: unknown filter %d" % (name, kind))
        rows.append(row)
        above = row
    return rows


def read_png(data, name, shape=STAGE1):
    """The picture as a list of lines of 0xRRGGBB values."""
    head, palette, clear, packed = None, None, None, []
    for kind, body in png_chunks(data, name):
        if kind == b"IHDR":
            if len(body) != 13:
                raise SlideError("%s: bad IHDR" % name)
            head = struct.unpack(">IIBBBBB", body)
        elif kind == b"PLTE":
            palette = [int.from_bytes(body[i:i + 3], "big")
                       for i in range(0, len(body) // 3 * 3, 3)]
        elif kind == b"tRNS":
            clear = body
        elif kind == b"IDAT":
            packed.append(body)
        elif not kind[0] & 0x20 and kind != b"IEND":
            raise SlideError("%s: unknown critical chunk %r" % (name, kind))
    if head is None:
        raise SlideError("%s: no IHDR" % name)
    width, height, depth, colour, _, _, interlace = head
    if (width, height) != shape[:2]:
        raise SlideError("%s: %dx%d, asked for %dx%d"
                         % (name, width, height, shape.width, shape.height))
    if interlace:
        raise SlideError("%s: interlaced PNG" % name)
    samples = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(colour)
    if samples is None or depth > 8 or depth not in (1, 2, 4, 8) or \
            (depth != 8 and colour not in (0, 3)):
        raise SlideError("%s: colour type %d with %d bits a sample is not read"
                         % (name, colour, depth))
    if clear is not None and (colour != 3 or any(a != 255 for a in clear)):
        raise SlideError("%s: transparency is not read" % name)
    line = (width * samples * depth + 7) // 8
    # Bounded: a small file must not expand to gigabytes.
    inflate = zlib.decompressobj()
    try:
        raw = inflate.decompress(b"".join(packed), (line + 1) * height + 1)
    except zlib.error as e:
        raise SlideError("%s: %s" % (name, e))
    rows = unfilter(raw, line, height, max(1, samples * depth // 8), name)
    if depth != 8:
        mask, per = (1 << depth) - 1, 8 // depth
        rows = [[row[x // per] >> (8 - depth - x % per * depth) & mask
                 for x in range(width)] for row in rows]
    if colour == 3:
        if palette is None or max(max(row) for row in rows) >= len(palette):
            raise SlideError("%s: a pixel names no palette entry" % name)
        return [[palette[v] for v in row] for row in rows]
    if colour in (0, 4):
        if colour == 4 and any(min(row[1::2]) != 255 for row in rows):
            raise SlideError("%s: transparency is not read" % name)
        scale = 255 // ((1 << depth) - 1)
        step = 2 if colour == 4 else 1
        return [[v * scale * 0x010101 for v in row[::step]] for row in rows]
    if colour == 6 and any(min(row[3::4]) != 255 for row in rows):
        raise SlideError("%s: transparency is not read" % name)
    return [[r << 16 | g << 8 | b for r, g, b in
             zip(row[0::samples], row[1::samples], row[2::samples])]
            for row in rows]


def write_png(pixels):
    raw = b"".join(b"\0" + b"".join(v.to_bytes(3, "big") for v in row)
                   for row in pixels)

    def chunk(kind, body):
        return (struct.pack(">I", len(body)) + kind + body
                + struct.pack(">I", zlib.crc32(kind + body)))
    head = struct.pack(">IIBBBBB", len(pixels[0]), len(pixels), 8, 2, 0, 0, 0)
    return (PNG_SIGNATURE + chunk(b"IHDR", head)
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


# ---- the slide file ----

def channels(colour):
    return colour >> 16, colour >> 8 & 255, colour & 255


def median_cut(counts, most):
    """At most `most` colours, as {colour: replacement}."""
    boxes = [sorted(counts)]
    while len(boxes) < most:
        best = None
        for number, box in enumerate(boxes):
            for c in range(3):
                values = [channels(v)[c] for v in box]
                spread = max(values) - min(values)
                if spread and (best is None or spread > best[0]):
                    best = (spread, number, c)
        if best is None:
            break
        _, number, c = best
        box = sorted(boxes[number], key=lambda v: (channels(v)[c], v))
        half, seen, cut = sum(counts[v] for v in box) / 2, 0, 1
        for cut in range(1, len(box)):
            seen += counts[box[cut - 1]]
            if seen >= half:
                break
        boxes[number:number + 1] = [box[:cut], box[cut:]]
    out = {}
    for box in boxes:
        total = sum(counts[v] for v in box)
        mean = 0
        for c in range(3):
            level = sum(channels(v)[c] * counts[v] for v in box)
            mean = mean << 8 | (level + total // 2) // total
        out.update((v, mean) for v in box)
    return out


def slide(pixels, name, reduce=False, shape=STAGE1):
    """(palette, pixel bytes) of one picture."""
    counts = {}
    for row in pixels:
        for v in row:
            counts[v] = counts.get(v, 0) + 1
    if len(counts) > shape.colours:
        if not reduce:
            raise SlideError("%s: %d colours, a slide has at most %d "
                             "(--reduce chooses %d)"
                             % (name, len(counts), shape.colours,
                                shape.colours))
        to = median_cut(counts, shape.colours)
        pixels = [[to[v] for v in row] for row in pixels]
        counts = set(to.values())
    palette = sorted(counts)
    index = {v: i for i, v in enumerate(palette)}
    palette += [0] * (shape.colours - len(palette))
    per = 8 // shape.depth
    out = bytearray()
    for row in pixels:
        line = [index[v] for v in row] + [0] * (-len(row) % per)
        for x in range(0, len(line), per):
            byte = 0
            for k in range(per):
                byte |= line[x + k] << k * shape.depth
            out.append(byte)
    return tuple(palette), bytes(out)


def pack_deck(deck):
    shape = checked_shape(deck.shape)
    if not 1 <= len(deck.slides) <= MAX_SLIDES:
        raise SlideError("%d slides, a file holds 1 to %d"
                         % (len(deck.slides), MAX_SLIDES))
    total = HEADER_BYTES + shape.slide_bytes * len(deck.slides)
    out = struct.pack("<4s7I", MAGIC, VERSION, len(deck.slides), shape.width,
                      shape.height, shape.stride, shape.depth, total)
    for palette, body in deck.slides:
        out += struct.pack("<%dI" % shape.colours, *palette) + body
    return out


def read_deck(data, name="deck"):
    """The Deck in a file. This tool reads only the stride it writes."""
    if len(data) < HEADER_BYTES:
        raise SlideError("%s: too short" % name)
    magic, version, count, width, height, stride, depth, total = \
        struct.unpack("<4s7I", data[:HEADER_BYTES])
    if magic != MAGIC or version != VERSION:
        raise SlideError("%s: not a slide file of version %d" % (name, VERSION))
    shape = checked_shape(Shape(width, height, depth))
    if stride != shape.stride or not 1 <= count <= MAX_SLIDES or \
            total != HEADER_BYTES + shape.slide_bytes * count or \
            total > len(data):
        raise SlideError("%s: its header does not fit its contents" % name)
    out = []
    pixels = 4 * shape.colours
    for at in range(HEADER_BYTES, total, shape.slide_bytes):
        out.append((struct.unpack("<%dI" % shape.colours,
                                  data[at:at + pixels]),
                    data[at + pixels:at + shape.slide_bytes]))
    return Deck(shape, out)


def slide_pixels(shape, one):
    palette, body = one
    per, mask = 8 // shape.depth, shape.colours - 1
    return [[palette[body[y * shape.stride + x // per]
                     >> x % per * shape.depth & mask]
             for x in range(shape.width)] for y in range(shape.height)]


def shown_sum(shape, one):
    """What kernel/drivers/video/slide_view.tkb's slide_view_sum reads back:
    the palette, then every 8th line and the last. The viewer in U
    (riscv32_core/program/viewer.tkb) reads back the lines only."""
    palette, body = one
    total = 0
    for v in palette:
        total = (total * 31 + v + 1) & 0xFFFFFFFF
    for y in range(shape.height):
        if y % 8 == 0 or y == shape.height - 1:
            for v in body[y * shape.stride:(y + 1) * shape.stride]:
                total = (total * 31 + v + 1) & 0xFFFFFFFF
    return total


def write_file(path, data):
    """Whole or not at all: a compile may be reading the old one."""
    folder = os.path.dirname(os.path.abspath(path))
    os.makedirs(folder, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=folder)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    os.chmod(name, 0o644)
    os.replace(name, path)


# ---- the test slides ----

# 5x7 letters, ten side by side, six columns apart. TAILS sit two rows lower.
GLYPHS = [("ABCDEFGHIJ", """
.###. ####. .###. ####. ##### ##### .###. #...# .###. ..###
#...# #...# #...# #...# #.... #.... #...# #...# ..#.. ...#.
#...# #...# #.... #...# #.... #.... #.... #...# ..#.. ...#.
##### ####. #.... #...# ####. ####. #.### ##### ..#.. ...#.
#...# #...# #.... #...# #.... #.... #...# #...# ..#.. ...#.
#...# #...# #...# #...# #.... #.... #...# #...# ..#.. #..#.
#...# ####. .###. ####. ##### #.... .#### #...# .###. .##..
"""), ("KLMNOPQRST", """
#...# #.... #...# #...# .###. ####. .###. ####. .#### #####
#..#. #.... ##.## ##..# #...# #...# #...# #...# #.... ..#..
#.#.. #.... #.#.# #.#.# #...# #...# #...# #...# #.... ..#..
##... #.... #.#.# #..## #...# ####. #...# ####. .###. ..#..
#.#.. #.... #...# #...# #...# #.... #.#.# #.#.. ....# ..#..
#..#. #.... #...# #...# #...# #.... #..#. #..#. ....# ..#..
#...# ##### #...# #...# .###. #.... .##.# #...# ####. ..#..
"""), ("UVWXYZ0123", """
#...# #...# #...# #...# #...# ##### .###. ..#.. .###. .###.
#...# #...# #...# #...# #...# ....# #...# .##.. #...# #...#
#...# #...# #...# .#.#. .#.#. ...#. #..## ..#.. ....# ....#
#...# #...# #.#.# ..#.. ..#.. ..#.. #.#.# ..#.. ...#. ..##.
#...# #...# #.#.# .#.#. ..#.. .#... ##..# ..#.. ..#.. ....#
#...# .#.#. ##.## #...# ..#.. #.... #...# ..#.. .#... #...#
.###. ..#.. #...# #...# ..#.. ##### .###. .###. ##### .###.
"""), ("456789.,:-", """
...#. ##### .###. ##### .###. .###. ..... ..... ..... .....
..##. #.... #.... ....# #...# #...# ..... ..... ..#.. .....
.#.#. ####. #.... ...#. #...# #...# ..... ..... ..#.. .....
#..#. ....# ####. ..#.. .###. .#### ..... ..... ..... #####
##### ....# #...# ..#.. #...# ....# ..... ..#.. ..#.. .....
...#. #...# #...# ..#.. #...# ....# ..#.. ..#.. ..#.. .....
...#. .###. .###. ..#.. .###. .###. ..#.. .#... ..... .....
"""), ("abcdefghij", """
..... #.... ..... ....# ..... ..##. .#### #.... ..#.. ...#.
..... #.... ..... ....# ..... .#..# #...# #.... ..... .....
.###. ####. .#### .#### .###. .#... #...# ####. .##.. ..##.
....# #...# #.... #...# #...# ###.. #...# #...# ..#.. ...#.
.#### #...# #.... #...# ##### .#... .#### #...# ..#.. ...#.
#...# #...# #.... #...# #.... .#... ....# #...# ..#.. #..#.
.#### ####. .#### .#### .#### .#... .###. #...# .###. .##..
"""), ("klmnopqrst", """
#.... .##.. ..... ..... ..... ####. .#### ..... ..... .#...
#.... ..#.. ..... ..... ..... #...# #...# ..... ..... .#...
#..#. ..#.. ##.#. ####. .###. #...# #...# #.##. .#### ###..
#.#.. ..#.. #.#.# #...# #...# #...# #...# ##..# #.... .#...
##... ..#.. #.#.# #...# #...# ####. .#### #.... .###. .#...
#.#.. ..#.. #.#.# #...# #...# #.... ....# #.... ....# .#..#
#..#. .###. #.#.# #...# .###. #.... ....# #.... ####. ..##.
"""), ("uvwxyz/()+", """
..... ..... ..... ..... #...# ..... ....# ...#. .#... .....
..... ..... ..... ..... #...# ..... ....# ..#.. ..#.. ..#..
#...# #...# #...# #...# #...# ##### ...#. ..#.. ..#.. ..#..
#...# #...# #.#.# .#.#. #...# ...#. ..#.. ..#.. ..#.. #####
#...# #...# #.#.# ..#.. .#### ..#.. .#... ..#.. ..#.. ..#..
#...# .#.#. #.#.# .#.#. ....# .#... #.... ..#.. ..#.. ..#..
.#### ..#.. .#.#. #...# .###. ##### #.... ...#. .#... .....
""")]
TAILS = "gpqy"


def glyph_table():
    table = {" ": []}
    for names, art in GLYPHS:
        rows = [line.split() for line in art.strip().splitlines()]
        if len(rows) != 7 or any(len(row) != len(names) for row in rows):
            raise SlideError("GLYPHS: %s is not seven rows" % names)
        for i, name in enumerate(names):
            low = 2 if name in TAILS else 0
            if any(len(row[i]) != 5 for row in rows):
                raise SlideError("GLYPHS: %s is not five wide" % name)
            table[name] = [(x, y + low) for y, row in enumerate(rows)
                           for x, dot in enumerate(row[i]) if dot == "#"]
    return table


def fill(picture, x, y, width, height, colour):
    if x < 0 or y < 0 or x + width > WIDTH or y + height > HEIGHT:
        raise SlideError("the test slide draws outside the picture")
    for row in picture[y:y + height]:
        row[x:x + width] = [colour] * width


def write_text(picture, table, x, y, scale, colour, text):
    for c in text:
        for dx, dy in table[c]:
            fill(picture, x + dx * scale, y + dy * scale, scale, scale, colour)
        x += 6 * scale


WHITE, BLACK, NAVY, FLAME, GOLD, GREY = \
    0xFFFFFF, 0x000000, 0x0000AA, 0xFF5500, 0xFFAA00, 0xAAAAAA
BRICK = 0xAA0000
SWATCHES = [0x000000, 0x0000AA, 0x00AA00, 0x00AAAA, 0xAA0000, 0xAA00AA,
            0xAA5500, 0xAAAAAA, 0x555555, 0x5555FF, 0x55FF55, 0x55FFFF,
            0xFF5555, 0xFF55FF, 0xFFFF55, 0xFFFFFF]


def test_pictures():
    table = glyph_table()

    def blank(colour):
        return [[colour] * WIDTH for _ in range(HEIGHT)]
    title = blank(NAVY)
    for step, colour in enumerate((FLAME, GOLD, WHITE)):
        inset = 24 * step
        for line in range(120 - 2 * inset):
            half = (line + 1) * (60 - inset) // (120 - 2 * inset)
            fill(title, 500 - half, 60 + 2 * inset + line, 2 * half, 1, colour)
    write_text(title, table, 40, 80, 10, WHITE, "Takibi")
    fill(title, 40, 220, 560, 6, GOLD)
    for y, text in ((260, "A kernel and its own language"),
                    (310, "Many mistakes are refused"),
                    (350, "when the kernel is compiled")):
        write_text(title, table, 40, y, 3, WHITE, text)
    write_text(title, table, 40, 430, 3, GREY, "github.com/takibi-lang/takibi")

    checks = blank(WHITE)
    fill(checks, 0, 0, WIDTH, 76, BRICK)
    write_text(checks, table, 30, 24, 4, WHITE, "The compiler checks")
    for i, text in enumerate(("an index stays in its array",
                              "a lock taken is given back",
                              "a page is freed only once",
                              "every outcome is handled",
                              "registers match hardware")):
        y = 116 + 66 * i
        fill(checks, 34, y + 2, 18, 18, FLAME)
        write_text(checks, table, 76, y, 3, BLACK, text)

    picture = blank(0x555555)
    write_text(picture, table, 30, 24, 4, 0xFFFFFF, "This picture")
    for i, text in enumerate(("RISC-V core on an FPGA board",
                              "640x480 with 16 colors",
                              "drawn by Takibi code, over HDMI")):
        write_text(picture, table, 30, 92 + 44 * i, 3, 0xFFFF55, text)
    for i, colour in enumerate(SWATCHES):
        fill(picture, 32 + 72 * (i % 8), 240 + 92 * (i // 8), 72, 92, colour)
    write_text(picture, table, 30, 444, 3, 0xFFFFFF,
               "keys: n next, p back, f first")
    return [title, checks, picture]


def test_deck():
    """Through the PNG writer and reader, the way any other slide goes."""
    return Deck(STAGE1, [slide(read_png(write_png(p), "test slide"),
                               "test slide") for p in test_pictures()])


# ---- self-test ----

def self_test():
    cases = 0

    def refused(what, part, action):
        nonlocal cases
        cases += 1
        try:
            action()
        except SlideError as e:
            if part in str(e):
                return
            raise SystemExit("FAIL slides: %s refused as %r" % (what, str(e)))
        raise SystemExit("FAIL slides: %s was accepted" % what)

    def expect(what, ok):
        nonlocal cases
        cases += 1
        if not ok:
            raise SystemExit("FAIL slides: " + what)

    pictures = test_pictures()
    data = pack_deck(test_deck())
    expect("the test deck is not the same twice",
           data == pack_deck(test_deck()))
    expect("a slide does not read back as its picture",
           [slide_pixels(STAGE1, one) for one in read_deck(data).slides]
           == pictures)
    expect("every test slide has 2 to 16 colours",
           all(2 <= len({v for row in p for v in row}) <= 16
               for p in pictures))
    first = read_deck(data).slides[0]
    moved = bytearray(first[1])
    moved[STAGE1.stride * 8] ^= 1
    expect("the sum misses a changed pixel",
           shown_sum(STAGE1, first)
           != shown_sum(STAGE1, (first[0], bytes(moved))))

    # Every PNG filter and the small depths, against a picture that varies.
    wave = [[(x * y & 7) * 0x111111 for x in range(WIDTH)]
            for y in range(HEIGHT)]
    plain = [b"".join(v.to_bytes(3, "big") for v in row) for row in wave]
    raw, above = bytearray(), bytes(WIDTH * 3)
    for y, row in enumerate(plain):
        kind = y % 5
        raw.append(kind)
        for i, v in enumerate(row):
            a = row[i - 3] if i >= 3 else 0
            b, c = above[i], above[i - 3] if i >= 3 else 0
            near = min((abs(b - c), 0, a), (abs(a - c), 1, b),
                       (abs(a + b - 2 * c), 2, c))[2]
            raw.append((v - (0, a, b, (a + b) // 2, near)[kind]) & 255)
        above = row

    def png(depth, colour, body, extra=b"", interlace=0, width=WIDTH):
        def chunk(kind, part):
            return (struct.pack(">I", len(part)) + kind + part
                    + struct.pack(">I", zlib.crc32(kind + part)))
        head = struct.pack(">IIBBBBB", width, HEIGHT, depth, colour, 0, 0,
                           interlace)
        return (PNG_SIGNATURE + chunk(b"IHDR", head) + extra
                + chunk(b"IDAT", zlib.compress(bytes(body)))
                + chunk(b"IEND", b""))
    good = png(8, 2, raw)
    expect("a PNG filter is undone wrongly", read_png(good, "w") == wave)
    bits = bytes([0] + [0b10100000] * (WIDTH // 8)) * HEIGHT
    ones = read_png(png(1, 0, bits), "bits")
    expect("one bit a pixel is read wrongly",
           ones[0][:4] == [0xFFFFFF, 0, 0xFFFFFF, 0])
    refused("a wrong width", "asked for", lambda: read_png(
        png(8, 2, raw, width=WIDTH - 1), "x"))
    refused("an interlaced PNG", "interlaced", lambda: read_png(
        png(8, 2, raw, interlace=1), "x"))
    refused("16 bits a sample", "is not read", lambda: read_png(
        png(16, 2, raw), "x"))
    refused("a transparent PNG", "transparency", lambda: read_png(
        png(8, 6, (b"\0" + b"\1\2\3\0" * WIDTH) * HEIGHT), "x"))
    refused("missing lines", "bytes of pixels", lambda: read_png(
        png(8, 2, raw[:-1]), "x"))
    refused("a changed byte", "CRC", lambda: read_png(
        good[:60] + bytes([good[60] ^ 1]) + good[61:], "x"))
    refused("a cut PNG", "truncated", lambda: read_png(good[:-20], "x"))
    refused("a pixel past the palette", "no palette entry", lambda: read_png(
        png(8, 3, (b"\0" + b"\1" * WIDTH) * HEIGHT,
            b"\0\0\0\3PLTE\0\0\0"
            + struct.pack(">I", zlib.crc32(b"PLTE\0\0\0"))), "x"))

    many = [[(x // 8) * 0x030201 for x in range(WIDTH)] for _ in range(HEIGHT)]
    refused("80 colours", "80 colours", lambda: slide(many, "x"))
    less = slide(many, "x", reduce=True)
    expect("--reduce is not the same twice",
           less == slide(many, "x", reduce=True))
    shown = {v for row in slide_pixels(STAGE1, less) for v in row}
    expect("--reduce left %d colours" % len(shown), 2 <= len(shown) <= 16)

    # Another shape: 960x540 at 1 bit, and a width that ends inside a byte.
    for wide in (Shape(960, 540, 1), Shape(13, 3, 1), Shape(7, 2, 4)):
        dots = [[0xFFFFFF if (x * 7 + y * 3) % 5 < 2 else 0x102030
                 for x in range(wide.width)] for y in range(wide.height)]
        shot = read_png(write_png(dots), "dots", wide)
        back = read_deck(pack_deck(Deck(wide, [slide(shot, "dots",
                                                     shape=wide)])))
        expect("%dx%d at %d bits does not read back" % wide,
               back.shape == wide
               and slide_pixels(wide, back.slides[0]) == dots)
    refused("3 colours at 1 bit", "3 colours", lambda: slide(
        [[0, 1, 2]], "x", shape=Shape(3, 1, 1)))
    refused("2 bits a pixel", "not a slide's shape", lambda: pack_deck(
        Deck(Shape(640, 480, 2), [first])))
    refused("a width of 0", "not a slide's shape", lambda: pack_deck(
        Deck(Shape(0, 480, 4), [first])))
    refused("no slide", "0 slides", lambda: pack_deck(Deck(STAGE1, [])))
    refused("65 slides", "65 slides", lambda: pack_deck(
        Deck(STAGE1, [first] * 65)))
    refused("a cut file", "does not fit", lambda: read_deck(data[:-1]))
    print("PASS slides: %d cases" % cases)


def convert(args):
    shape, reduce = STAGE1, False
    while args and args[0].startswith("--"):
        option = args.pop(0)
        if option == "--reduce":
            reduce = True
        elif option == "--size" and args:
            size = args.pop(0).split("x")
            if len(size) != 2 or not all(v.isdigit() for v in size):
                raise SlideError("--size is WIDTHxHEIGHT")
            shape = Shape(int(size[0]), int(size[1]), shape.depth)
        elif option == "--depth" and args and args[0].isdigit():
            shape = shape._replace(depth=int(args.pop(0)))
        else:
            return False
    if len(args) < 2:
        return False
    checked_shape(shape)
    out = []
    for name in args[1:]:
        with open(name, "rb") as f:
            out.append(slide(read_png(f.read(), name, shape), name, reduce,
                             shape))
    write_file(args[0], pack_deck(Deck(shape, out)))
    print("%s: %d slides, %dx%d at %d bits" % ((args[0], len(out)) + shape))
    return True


def main(argv):
    args = argv[1:]
    try:
        if args[:1] == ["convert"]:
            if convert(args[1:]):
                return 0
        elif args[:1] == ["test-pngs"] and len(args) == 2:
            for i, picture in enumerate(test_pictures()):
                write_file(os.path.join(args[1], "slide%d.png" % (i + 1)),
                           write_png(picture))
            return 0
        elif args[:1] == ["test-deck"] and len(args) == 2:
            write_file(args[1], pack_deck(test_deck()))
            return 0
        elif args[:1] == ["render"] and len(args) == 4:
            with open(args[1], "rb") as f:
                shape, slides = read_deck(f.read(), args[1])
            number = int(args[2]) if args[2].isdigit() else 0
            if not 1 <= number <= len(slides):
                raise SlideError("%s has no slide %d" % (args[1], number))
            rows = slide_pixels(shape, slides[number - 1])
            write_file(args[3], b"P6\n%d %d\n255\n" % shape[:2]
                       + b"".join(v.to_bytes(3, "big")
                                  for row in rows for v in row))
            return 0
        elif args == ["self-test"]:
            self_test()
            return 0
    except (SlideError, OSError) as e:
        print("FAIL slides: %s" % e, file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
