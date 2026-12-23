#!/usr/bin/env python3
"""A captured HDMI frame against a slide (GitHub issue #1628).

slides_capture_check.py DECK.tks NUMBER FRAME.ppm
slides_capture_check.py self-test

FRAME.ppm is what takibi-hardware's scripts/hdmi_capture.sh writes: 640x480,
from a USB dongle that shares colour between neighbouring pixels (YUYV) and
stretches the levels. So pixels are not compared one by one. The slide's
colours go through the dongle's level curve (capture_level, the one
takibi-hardware's ip/hdmi/hdmi_check.ml measured), both pictures are averaged
over blocks of 4x4 pixels, and a block is wrong when any channel is more than
TOLERANCE from what it should be. A frame passes with at most WRONG_BLOCKS
wrong blocks of the 19200.

The same frame must fail against every other slide of the file, the slide
moved 4 pixels right, the slide moved 4 lines down, and the slide with red
and blue exchanged. If one of them passes too, the frame proves nothing about
this slide and the check fails, saying which. So a slide needs some red or
blue, some detail, and to differ from the others; a grey one is refused.

Not seen: a move of less than about 3 pixels, a wrong detail smaller than
WRONG_BLOCKS blocks, a colour wrong by less than TOLERANCE, and a dongle with
another level curve, which gives a false failure rather than a false pass.
"""
import random
import sys

import slides

BLOCK = 4
TOLERANCE = 90
WRONG_BLOCKS = 96
WIDTH, HEIGHT = slides.WIDTH, slides.HEIGHT


def capture_level(v):
    return max(0, min(255, v * 224 // 100 - 150))


def read_ppm(data, name):
    parts = data.split(None, 4)
    if len(parts) != 5 or parts[0] != b"P6" or parts[3] != b"255":
        raise slides.SlideError("%s: not a binary PPM" % name)
    if (int(parts[1]), int(parts[2])) != (WIDTH, HEIGHT):
        raise slides.SlideError("%s: %dx%d, expected %dx%d" % (
            name, int(parts[1]), int(parts[2]), WIDTH, HEIGHT))
    size = WIDTH * HEIGHT * 3
    # One white space ends the header; the pixels may start with more of it.
    pixels = data[len(data) - size:]
    if len(data) < size or not data[:len(data) - size].endswith(b"255\n"):
        raise slides.SlideError("%s: wrong length" % name)
    return pixels


def blocks(planes):
    """Sums over BLOCK x BLOCK pixels, one flat list a channel."""
    out = []
    for plane in planes:
        sums = []
        for top in range(0, HEIGHT, BLOCK):
            line = [sum(column) for column in
                    zip(*(plane[y] for y in range(top, top + BLOCK)))]
            sums += [sum(line[x:x + BLOCK]) for x in range(0, WIDTH, BLOCK)]
        out.append(sums)
    return out


def frame_blocks(pixels):
    line = WIDTH * 3
    return blocks([[pixels[y * line + c:(y + 1) * line:3]
                    for y in range(HEIGHT)] for c in range(3)])


def slide_blocks(rows, swap=False, right=0, down=0):
    order = (2, 1, 0) if swap else (0, 1, 2)
    level = {v: [capture_level(c) for c in slides.channels(v)]
             for row in rows for v in set(row)}
    rows = [rows[max(0, y - down)] for y in range(HEIGHT)]
    if right:
        rows = [row[:1] * right + row[:-right] for row in rows]
    return blocks([[[level[v][c] for v in row] for row in rows]
                   for c in order])


def wrong(got, want):
    limit = TOLERANCE * BLOCK * BLOCK
    return sum(1 for a, b, c, x, y, z in zip(*got, *want)
               if abs(a - x) > limit or abs(b - y) > limit
               or abs(c - z) > limit)


def candidates(deck, number):
    """What the frame must look like for slide `number` (from 1), and the
    named pictures it must not pass for."""
    if deck.shape[:2] != (WIDTH, HEIGHT):
        raise slides.SlideError("the slides are not %dx%d" % (WIDTH, HEIGHT))
    pictures = [slides.slide_pixels(deck.shape, one) for one in deck.slides]
    if not 1 <= number <= len(pictures):
        raise slides.SlideError("no slide %d" % number)
    rows = pictures[number - 1]
    others = [("slide %d" % (i + 1), slide_blocks(p))
              for i, p in enumerate(pictures) if i != number - 1]
    others += [("moved right", slide_blocks(rows, right=BLOCK)),
               ("moved down", slide_blocks(rows, down=BLOCK)),
               ("red and blue exchanged", slide_blocks(rows, swap=True))]
    return number, slide_blocks(rows), others


def check(wanted, pixels, out=print):
    """None, or why the frame does not show candidates()'s slide."""
    number, want, others = wanted
    got = frame_blocks(pixels)
    own = wrong(got, want)
    out("slide %d: %d wrong blocks (at most %d)" % (number, own, WRONG_BLOCKS))
    if own > WRONG_BLOCKS:
        return "the frame does not show slide %d" % number
    same = []
    for what, want in others:
        count = wrong(got, want)
        out("  %s (must fail): %d wrong blocks" % (what, count))
        if count <= WRONG_BLOCKS:
            same.append(what)
    if same:
        return "the frame would also pass as: " + ", ".join(same)
    return None


def dongle(rows):
    """What the dongle makes of a picture: levels, shared colour, noise."""
    pairs = {}

    def pair(two):
        rgb = [[capture_level(c) for c in slides.channels(v)] for v in two]
        luma = [(r * 77 + g * 150 + b * 29) / 256 for r, g, b in rgb]
        tint = [(rgb[0][c] + rgb[1][c] - luma[0] - luma[1]) / 2
                for c in range(3)]
        return [int(y + tint[c]) for y in luma for c in range(3)]
    clean = []
    for row in rows:
        for two in zip(row[::2], row[1::2]):
            if two not in pairs:
                pairs[two] = pair(two)
            clean += pairs[two]
    noise = random.Random(1).randbytes(len(clean))
    return bytes(max(0, min(255, v + n % 13 - 6))
                 for v, n in zip(clean, noise))


def self_test():
    deck = slides.test_deck()
    pictures = [slides.slide_pixels(deck.shape, one) for one in deck.slides]
    cases = 0

    def quiet(_):
        pass

    def expect(what, refusal, wanted, rows):
        nonlocal cases
        cases += 1
        got = check(wanted, dongle(rows), quiet)
        if (got is None) != (refusal is None) or (refusal or "") not in (got or ""):
            raise SystemExit("FAIL slides-capture-check: %s: %r, expected %r"
                             % (what, got, refusal))
    absent = "does not show"
    first = candidates(deck, 1)
    expect("slide 1", None, first, pictures[0])
    expect("slide 2", None, candidates(deck, 2), pictures[1])
    expect("slide 3", None, candidates(deck, 3), pictures[2])
    rows = pictures[0]
    # The two most used colours exchanged, as a wrong palette index would.
    counts = {}
    for row in rows:
        for v in row:
            counts[v] = counts.get(v, 0) + 1
    one, two = sorted(counts, key=lambda v: (-counts[v], v))[:2]
    swap = {one: two, two: one}
    for what, shown in [
            ("another slide", pictures[1]),
            ("moved right", [row[:1] * 4 + row[:-4] for row in rows]),
            ("moved left", [row[4:] + row[-1:] * 4 for row in rows]),
            ("moved down", rows[:1] * 4 + rows[:-4]),
            ("moved up", rows[4:] + rows[-1:] * 4),
            ("red for blue", [[(v & 255) << 16 | v & 0xFF00 | v >> 16
                               for v in row] for row in rows]),
            ("two colours exchanged", [[swap.get(v, v) for v in row]
                                       for row in rows]),
            ("black", [[0] * WIDTH] * HEIGHT)]:
        expect(what, absent, first, shown)
    flat = [[0xFFFFFF] * WIDTH] * HEIGHT
    expect("a blank slide", "would also pass", candidates(
        deck._replace(slides=[slides.slide(flat, "flat")]), 1), flat)
    expect("the same slide twice", "would also pass as: slide 2",
           candidates(deck._replace(slides=deck.slides[:1] * 2), 1),
           pictures[0])
    print("PASS slides-capture-check: %d cases" % cases)


def main(argv):
    try:
        if argv[1:] == ["self-test"]:
            self_test()
            return 0
        if len(argv) == 4 and argv[2].isdigit():
            with open(argv[1], "rb") as f:
                deck = slides.read_deck(f.read(), argv[1])
            with open(argv[3], "rb") as f:
                pixels = read_ppm(f.read(), argv[3])
            refusal = check(candidates(deck, int(argv[2])), pixels)
            if refusal:
                print("FAIL slides-capture-check: " + refusal)
                return 1
            print("PASS slides-capture-check: slide %s" % argv[2])
            return 0
    except (slides.SlideError, OSError) as e:
        print("FAIL slides-capture-check: %s" % e, file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
