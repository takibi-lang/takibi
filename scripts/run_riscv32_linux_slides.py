#!/usr/bin/env python3
"""The slides from a user program on Linux (GitHub issue #2588): the image for
the takibi-hardware SoC with its framebuffer (FB=1), and a check of it without
the board.

run_riscv32_linux_slides.py [--build-only | --controls] <takibi> <build-dir>
    The image is the Linux that takibi-hardware pins, built by that checkout's
    own sw/linux/build-kernel.sh with its configuration and the few options of
    kernel/tests/riscv32_linux/kernel.config. Its initramfs has the slide viewer
    as /init, kernel/tests/riscv32_core/program/viewer.tkb, the program that
    Takibi's kernel runs too, the slide file as /slides.tks, /dev/console and
    /dev/mem. No C library and no other program is in it. The slides are the test
    slides or the file that TAKIBI_SLIDES names. <build-dir>/kernel.bin is what
    goes into the flash kernel slot, and kernel.files/slides.tks its slide file.

    --build-only stops there; scripts/fpga_i9.sh hdmi-linux-slides calls it.
    Otherwise the image boots on takibi-hardware's instruction-level model of the
    SoC, to which kernel/tests/riscv32_linux/slides_model.ml adds the framebuffer.
    Keys change the slides, and at each prompt the registers and the pixels that
    the model holds must be that slide of the slide file, to the pixel, palette
    and output enable included; then the program's lines must be the file's.
    Then Takibi's own slides image boots on the same model, with the same viewer
    and keys. It must show the same slides, and no draw may take more than
    TAKIBI_DRAW instructions from the key to the prompt (#2591).

--controls also boots images that must be refused: a slide with one wrong pixel
that the viewer's sum does not cover, two slides exchanged, a slide file with a
wrong magic number, no /dev/mem, and a program that says nothing; and a Takibi
kernel whose lock sampler is left on, which takes more instructions.

What this does not show: that the HDMI pins carry the picture, that no store
stays in a cache on its way to the pixels, and any timing. The model has no
caches and no scan-out. The board run has them all.
"""
import os
import re
import subprocess
import sys
import tempfile
import time

import run_riscv32_core_qemutest as core
import run_riscv32_kernel_qemutest as harness
import slides
from pass_line import report_pass
from run_riscv32_bare_qemutest import hardware_checkout

ROOT = harness.ROOT
LANE = "riscv32-linux-slides"
HERE = "kernel/tests/riscv32_linux/"
CONFIG = HERE + "kernel.config"
MODEL_SOURCE = HERE + "slides_model.ml"
MODEL_DUNE = """(executable
 (name slides_model)
 (libraries soc_model rv32_model fb base stdio))
"""
BOOT_ROM = "sw/linux/boot/boot.bin"
TREE = "models/soc_model/bin/gen.exe"
# Soc_map's flash_bytes - flash_kernel_offset.
SLOT_BYTES = 0x800000 - 0x210000
# Of the 8 MiB of RAM, for the image, its zeros and the unpacked slides together.
# Measured on the model on 2026-12-26: 31 test slides, 7117048 bytes, run and 32,
# 7278904, end in Linux's "Out of memory".
RAM_BYTES = 7120000
# The same image from the same input.
FIXED = {"KBUILD_BUILD_TIMESTAMP": "2026-12-26", "KBUILD_BUILD_USER": "takibi",
         "KBUILD_BUILD_HOST": "takibi", "KBUILD_BUILD_VERSION": "1"}
REGISTER_BYTES = 0x100  # as slides_model.ml writes them
WAY = b"slides: the screen is mapped through /dev/mem\n"
MAX_INSTRUCTIONS = 400000000
# Measured on 2026-12-27 with #2612: 3601179, and 4030547 with the lock sampler
# left on. Before: 3870674 on 2026-12-26, 4865758 before #2593 and 7042880 before
# #2591; Linux takes 838659.
# A limit against waste that nobody sees, such as a sampler that is left on: raise
# it for a reason that the commit names, lower it when a draw gets cheaper.
TAKIBI_DRAW = 3900000
SAMPLER = "kernel/kernel/profile_session.tkb"
SAMPLER_STOP = "fn irqsoff_standing_stop() { atomic_word_store(&irqsoff_standing_stopped, %d); }"
DRAWN = re.compile(r"\[model\] draw \d+: (\d+) instructions")
TIMEOUT = 600.0


def fail(why):
    raise SystemExit("FAIL %s: %s" % (LANE, why))


def viewer(takibi, out):
    os.makedirs(out, exist_ok=True)
    start = os.path.join(out, "start.s.o")
    harness.assemble(os.path.join(ROOT, core.PROGRAM_DIR, "start.S"), start)
    return core.program_link(
        [start, core.program_object(takibi, "viewer", out)],
        os.path.join(out, "viewer.elf"),
        ["-static", "-z", "separate-code", "--image-base=%#x" % core.PROGRAM_BASE],
        core.ET_EXEC)


MEM_NODE = "nod /dev/mem 600 0 0 c 1 1\n"


def image_build(takibi, hardware, out, deck, name="kernel", nodes=MEM_NODE, plant=None):
    """The path of <name>.bin, the image with the slide file's bytes deck. The
    controls' images differ in nodes, the device files beside the console, or in
    plant, which changes the program's bytes."""
    program = viewer(takibi, out)
    files = os.path.join(out, name + ".files")
    os.makedirs(files, exist_ok=True)
    slides.write_file(os.path.join(files, "init"), plant(program) if plant else program)
    slides.write_file(os.path.join(files, "slides.tks"), deck)
    listing = os.path.join(files, "initramfs.list")
    slides.write_file(listing, (
        "dir /dev 755 0 0\nnod /dev/console 600 0 0 c 5 1\n%s"
        "file /init %s/init 755 0 0\nfile /slides.tks %s/slides.tks 644 0 0\n"
        % (nodes, files, files)).encode())
    kernel = os.path.join(out, "linux")
    done = core.hardware_run(
        hardware, 'exec sw/linux/build-kernel.sh "${@:2}"',
        [kernel, listing, os.path.join(ROOT, CONFIG)], env=dict(os.environ, **FIXED))
    log = os.path.join(out, name + ".log")
    slides.write_file(log, done.stdout + done.stderr)
    if done.returncode:
        sys.stderr.write("\n".join((done.stdout + done.stderr).decode(
            errors="replace").splitlines()[-20:]) + "\n")
        fail("the kernel does not build (%s)" % log)
    with open(os.path.join(kernel, "arch/riscv/boot/Image"), "rb") as f:
        data = f.read()
    if len(data) > SLOT_BYTES:
        fail("the image has %d bytes and the flash kernel slot %d"
             % (len(data), SLOT_BYTES))
    in_ram = int.from_bytes(data[16:24], "little")
    if in_ram + len(deck) > RAM_BYTES:
        fail("too many slides: Linux needs %d bytes and they %d, and there is room "
             "for %d" % (in_ram, len(deck), RAM_BYTES))
    path = os.path.join(out, name + ".bin")
    slides.write_file(path, data)
    print("%s: %d bytes, %d in RAM with its zeros; the slot has %d" % (
        path, len(data), in_ram, SLOT_BYTES))
    return path


def model_build(hardware, out):
    """(model, boot ROM, device tree): the board's flash and SoC have the last two."""
    exe = core.hardware_build(hardware, out, MODEL_SOURCE, MODEL_DUNE, (BOOT_ROM, TREE))
    source, tree = os.path.join(out, "soc.dts"), os.path.join(out, "soc.dtb")
    slides.write_file(source, subprocess.run(
        [os.path.join(out, "gen.exe"), "dts"], check=True, capture_output=True).stdout)
    harness.run([os.path.join(os.path.dirname(out), "linux/scripts/dtc/dtc"), "-q",
                 "-I", "dts", "-O", "dtb", "-o", tree, source])
    return exe, os.path.join(out, "boot.bin"), tree


def model_boot(model, image, limit=MAX_INSTRUCTIONS):
    """(refusal of the model or None, UART text, screens, seconds, the
    instructions of each draw after the first)."""
    out = image + ".screens"
    os.makedirs(out, exist_ok=True)
    for name in os.listdir(out):
        os.remove(os.path.join(out, name))
    exe, rom, tree = model
    start = time.monotonic()
    try:
        done = subprocess.run(
            [exe, rom, tree, image, "--out", out, "--max", str(limit), "--keys",
             ",".join(keys for keys, _ in harness.SLIDES_TYPED)],
            stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)
    except subprocess.TimeoutExpired as e:
        return "the model did not end", e.stdout or b"", [], TIMEOUT, []
    screens = []
    for n in range(1, len(os.listdir(out)) + 1):
        with open(os.path.join(out, "screen-%d" % n), "rb") as f:
            data = f.read()
        screens.append((data[:core.FB_REGISTERS], data[REGISTER_BYTES:]))
    said = done.stderr.decode(errors="replace").strip()
    print(said)
    return (said if done.returncode else None, done.stdout.replace(b"\r", b""),
            screens, time.monotonic() - start,
            [int(count) for count in DRAWN.findall(said)])


def fault(bad, text, screens, deck, way=WAY):
    """What is wrong with a run, or None. The pixels go first."""
    numbers = [1] + [number for _, number in harness.SLIDES_TYPED]
    for draw, (number, (registers, window)) in enumerate(zip(numbers, screens), 1):
        palette, pixels = deck.slides[number - 1]
        # The model's pixels start as 0xa5.
        wrong = core.fb_fault(registers, window, b"\xa5" * (core.FB_WINDOW - core.FB_BYTES),
                              picture=(pixels, palette))
        if wrong:
            return "slide %d, draw %d: %s" % (number, draw, wrong)
    if bad:
        return bad
    if len(screens) != len(numbers):
        return "%d screens, not %d" % (len(screens), len(numbers))
    if not text.endswith(way + core.slides_lines(deck) + b"> \n"):
        return "wrong lines"
    return None


def silent(program):
    """The viewer without its word for a drawn slide."""
    planted = program.replace(b"slide \0", b"\0lide \0")
    if program.count(b"slide \0") != 1:
        fail("the viewer has no such text")
    return planted


def controls(takibi, hardware, model, out, deck):
    """Boots each image that must be refused; their number."""
    good, panic = slides.pack_deck(deck), "[model] a kernel panic"
    decks = {name: (what, other, refusal)
             for name, what, other, refusal in core.wrong_decks()}
    # name, what, how the image differs, the refusal's start, a line it must have
    runs = [(name, decks[name][0], {"deck": decks[name][1]}, decks[name][2], WAY)
            for name in ("one-pixel", "exchanged")]
    runs += [
        ("magic", decks["magic"][0], {"deck": decks["magic"][1]}, panic, decks["magic"][2]),
        ("no-mem", "no /dev/mem", {"nodes": ""}, panic, b"no framebuffer\n"),
        ("silent", "a program that does not say its slide", {"plant": silent},
         "wrong lines", WAY)]
    for name, what, change, refusal, line in runs:
        image = image_build(takibi, hardware, out, name=name, **{"deck": good, **change})
        bad, text, screens, _, _ = model_boot(model, image)
        seen = fault(bad, text, screens, deck)
        if seen is None or not seen.startswith(refusal) or line not in text:
            sys.stdout.write(text.decode(errors="replace"))
            fail("control: %s: %s" % (what, seen or "accepted"))
        print("control: %s: refused: %s" % (what, seen))
        sys.stdout.flush()
    return len(runs)


def takibi_boot(takibi, model, out, deck, cwd=ROOT):
    """Takibi's kernel on the same model: (what is wrong or None, the UART text,
    the instructions of its dearest draw)."""
    image = core.slides_build(takibi, out, cwd)
    bad, text, screens, _, draws = model_boot(model, image)
    seen = fault(bad, text.replace(core.KERNEL_WAITS, b""), screens, deck, b"")
    if seen is None and len(draws) != len(harness.SLIDES_TYPED):
        seen = "%d draws counted" % len(draws)
    if seen is None and max(draws) > TAKIBI_DRAW:
        seen = "a draw takes %d instructions and may take %d" % (max(draws), TAKIBI_DRAW)
    return seen, text, max(draws, default=0)


def takibi_control(takibi, model, out, deck):
    """The sampler left on must be refused, by the limit and nothing else."""
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        tree = core.planted_tree(tmp, core.planted_texts(
            {SAMPLER: (SAMPLER_STOP % 1, SAMPLER_STOP % 0)}))
        seen, text, _ = takibi_boot(takibi, model, os.path.join(out, "sampler"), deck, tree)
    if seen is None or not seen.startswith("a draw takes"):
        sys.stdout.write(text.decode(errors="replace"))
        fail("control: the lock sampler left on: %s" % (seen or "accepted"))
    print("control: the lock sampler left on: refused: %s" % seen)
    return 1


def main(argv):
    args = [a for a in argv[1:] if a not in ("--controls", "--build-only")]
    if len(args) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    takibi, out = os.path.abspath(args[0]), os.path.abspath(args[1])
    os.makedirs(out, exist_ok=True)
    hardware = hardware_checkout()
    if "--build-only" in argv[1:]:
        image_build(takibi, hardware, out, slides.pack_deck(core.slides_deck()))
        return 0
    if os.environ.get("TAKIBI_SLIDES"):
        fail("runs on the test slides; unset TAKIBI_SLIDES")
    deck = slides.test_deck()
    image = image_build(takibi, hardware, out, slides.pack_deck(deck))
    model = model_build(hardware, os.path.join(out, "model"))
    bad, text, screens, seconds, _ = model_boot(model, image)
    sys.stdout.write(text.decode(errors="replace"))
    seen = fault(bad, text, screens, deck)
    if seen:
        fail(seen)
    seen, text, dearest = takibi_boot(takibi, model, os.path.join(out, "takibi"), deck)
    if seen:
        sys.stdout.write(text.decode(errors="replace"))
        fail("Takibi's kernel: " + seen)
    if "--controls" in argv[1:]:
        count = (controls(takibi, hardware, model, out, deck)
                 + takibi_control(takibi, model, out, deck))
        report_pass(LANE + "-controls", "wrong pictures, a missing /dev/mem, a "
                    "silent program and a sampler left on are refused", refusals=count)
        return 0
    report_pass(LANE, "a Takibi program on Linux drew the slides through /dev/mem, "
                "changed by typed keys, and the model's framebuffer held those of "
                "the slide file to the pixel, in %.1fs; so does Takibi's kernel, "
                "in %d instructions a draw" % (seconds, dearest), screens=len(screens))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
