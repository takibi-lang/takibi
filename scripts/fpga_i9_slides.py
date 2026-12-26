#!/usr/bin/env python3
"""Show every slide on the Colorlight i9 and compare what HDMI carries
(GitHub issue #1628, stage a).

fpga_i9_slides.py [--first <line>] <tty> <deck.tks> <hdmi_capture.sh> <out-dir> -- <program...>

Opens the serial port, runs the program command (flash and load), and waits
for the line of slide 1 (from the kernel harness, or from the viewer that the
linked kernel or Linux runs in U; all print the same lines). With --first,
<line> must have come before that one. Then it types keys and expects one
line for each slide drawn, with the sum the slide file gives: n up to the
last slide, a key without a meaning and n once more (no line for either), p,
and f. Slide 1 to the last are captured as they first appear and slide 1 again
at the end; scripts/slides_capture_check.py compares each frame. The frames stay
in <out-dir>, as PPM and as PNG.

Last it reports, without judging it, the time from a key to the kernel's line
and from that line to the first captured frame with the new slide: what
somebody sees who shows the dongle's picture on a laptop, minus the laptop's
own display. The caller holds the fpga-i9 lease (scripts/fpga_i9.sh).
"""
import os
import re
import subprocess
import sys
import threading
import time

import serial

import slides
import slides_capture_check

LINE = re.compile(rb"slide (\d+)/(\d+) draw (\d+) sum ([0-9a-f]{8})\r?\n")
# The boot copies the image from the SPI flash first.
BOOT_SECONDS = 60.0
KEY_SECONDS = 10.0
QUIET_SECONDS = 1.0
CAPTURE_SECONDS = 60.0
STREAM_SECONDS = 20.0


class Failed(Exception):
    pass


class Board:
    def __init__(self, port, log, deck):
        self.port, self.log, self.deck = port, log, deck
        self.received, self.draw, self.at = b"", 0, 0

    def line(self, seconds):
        """The next slide line as a match, or None after `seconds`."""
        deadline = time.monotonic() + seconds
        # fixed-deadline: a board session, not slowed by host load (#1966)
        while True:
            found = LINE.search(self.received, self.at)
            if found:
                self.at = found.end()
                return found
            if time.monotonic() >= deadline:
                return None
            # What is there, or the first byte to come: a read of more waits for
            # the port's whole timeout, which delay() would measure (#2591).
            chunk = self.port.read(self.port.in_waiting or 1)
            self.log.write(chunk)
            self.log.flush()
            self.received += chunk

    def expect(self, number, seconds):
        self.draw += 1
        found = self.line(seconds)
        if found is None:
            raise Failed("no line for slide %d within %.0fs; %d bytes received,"
                         " the last %r" % (number, seconds, len(self.received),
                                           self.received[-120:]))
        got = tuple(int(found.group(i)) for i in (1, 2, 3)) + (
            int(found.group(4), 16),)
        want = (number, len(self.deck.slides), self.draw,
                slides.shown_sum(self.deck.shape, self.deck.slides[number - 1]))
        if got != want:
            raise Failed("(slide, slides, draw, sum) is %r, expected %r"
                         % (got, want))

    def key(self, key, number=None):
        """Type `key`; expect slide `number`, or no line at all."""
        self.port.write(key)
        if number is not None:
            self.expect(number, KEY_SECONDS)
        else:
            found = self.line(QUIET_SECONDS)
            if found:
                raise Failed("key %r drew %r" % (key, found.group(0)))


def capture(script, deck, number, path):
    # The capture script tells a frame from the first ones after a lock by
    # reading 90 of them; so an old frame of the last slide is not kept.
    subprocess.run([script, path], check=True, timeout=CAPTURE_SECONDS)
    with open(path, "rb") as f:
        pixels = slides_capture_check.read_ppm(f.read(), path)
    # For people to look at, beside the PPM, also when the check fails.
    line = deck.shape.width * 3
    slides.write_file(path[:-len(".ppm")] + ".png", slides.write_png(
        [[int.from_bytes(pixels[at + x:at + x + 3], "big")
          for x in range(0, line, 3)] for at in range(0, len(pixels), line)]))
    refusal = slides_capture_check.check(
        slides_capture_check.candidates(deck, number), pixels)
    if refusal:
        raise Failed("%s (%s)" % (refusal, path))


def delay(board, deck):
    """Slide 1 is shown: seconds from n to its line, and from the line to
    the first streamed frame nearer to slide 2; None when none came."""
    width, height = deck.shape[:2]
    spots = range(0, width * height, 97)
    levels = []
    for one in deck.slides[:2]:
        flat = [v for row in slides.slide_pixels(deck.shape, one) for v in row]
        levels.append([slides_capture_check.capture_level(c) for i in spots
                       for c in slides.channels(flat[i])])

    def distance(frame, level):
        return sum(abs(frame[i * 3 + c] - level[k * 3 + c])
                   for k, i in enumerate(spots) for c in range(3))
    device = os.environ.get("HDMI_DEVICE", "/dev-host/video0")
    stream = subprocess.Popen(
        ["ffmpeg", "-loglevel", "error", "-nostdin", "-fflags", "nobuffer",
         "-f", "v4l2", "-input_format", "yuyv422", "-video_size",
         "%dx%d" % (width, height), "-i", device, "-f", "rawvideo",
         "-pix_fmt", "rgb24", "-"], stdout=subprocess.PIPE)
    seen, ready, changed = [], threading.Event(), threading.Event()

    # Reads until the stream ends, also after the change was seen: ffmpeg
    # blocked on a full pipe does not act on SIGTERM.
    def read():
        frames = 0
        while True:
            frame = stream.stdout.read(width * height * 3)
            now = time.monotonic()
            if len(frame) < width * height * 3:
                return
            frames += 1
            if frames == 90:
                ready.set()
            if frames > 90 and not seen and distance(frame, levels[1]) < \
                    distance(frame, levels[0]):
                seen.append(now)
                changed.set()
    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    try:
        if not ready.wait(STREAM_SECONDS):
            return None
        typed = time.monotonic()
        board.key(b"n", 2)
        line = time.monotonic()
        changed.wait(KEY_SECONDS)
        return (line - typed, seen[0] - line) if seen else None
    finally:
        stream.terminate()
        try:
            stream.wait(STREAM_SECONDS)
        except subprocess.TimeoutExpired:
            stream.kill()
            stream.wait()


def run(board, script, deck, out, first=None):
    last = len(deck.slides)

    def shot(number, name):
        capture(script, deck, number, os.path.join(out, name + ".ppm"))
    board.expect(1, BOOT_SECONDS)
    if first is not None and first.encode() not in board.received[:board.at]:
        raise Failed("the line %r did not come before slide 1" % first)
    shot(1, "slide1")
    for number in range(2, last + 1):
        board.key(b"n", number)
        shot(number, "slide%d" % number)
    board.key(b"x")
    board.key(b"n")
    if last > 1:
        board.key(b"p", last - 1)
    board.key(b"f", 1)
    shot(1, "slide1-again")
    if last > 1:
        times = delay(board, deck)
        if times is None:
            print("delay: no frame of slide 2 was seen in the stream")
        else:
            print("delay: key to kernel line %.0f ms, line to captured frame "
                  "%.0f ms" % (times[0] * 1000, times[1] * 1000))
    print("PASS fpga-i9-hdmi-slides: %d slides over HDMI, changed by keys"
          % last)


def main(argv):
    first = None
    if argv[1:2] == ["--first"] and len(argv) > 2:
        first, argv = argv[2], argv[:1] + argv[3:]
    if len(argv) < 7 or argv[5] != "--":
        sys.stderr.write(__doc__)
        return 2
    tty, name, script, out = argv[1:5]
    os.makedirs(out, exist_ok=True)
    try:
        with open(name, "rb") as f:
            deck = slides.read_deck(f.read(), name)
        with serial.Serial(tty, 115200, timeout=0.05) as port, \
                open(os.path.join(out, "uart.log"), "wb") as log:
            port.reset_input_buffer()
            program = subprocess.run(argv[6:])
            if program.returncode != 0:
                raise Failed("the program command exited %d"
                             % program.returncode)
            run(Board(port, log, deck), script, deck, out, first)
    except (Failed, slides.SlideError, OSError,
            subprocess.SubprocessError) as e:
        print("FAIL fpga-i9-hdmi-slides: %s" % e)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
