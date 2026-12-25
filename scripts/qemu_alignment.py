"""QEMU arguments that end a run at its first misaligned load or store (GitHub
issue #2531), for the riscv32 lanes. QEMU does such an access; the
takibi-hardware SoC traps, and the kernel has no way on from a trap of its own.

What it sees is what a run does: a pass says that these programs made no
misaligned access, not that none can. It counts every mode, so a program in U
that makes one fails its lane too. The plugin is scripts/qemu_alignment.c, built
with the C compiler that the OCaml toolchain needs anyway."""
import os
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE = os.path.join(HERE, "qemu_alignment.c")
# How the line starts that QEMU writes to its standard error before it exits.
REFUSED = b"misaligned access"


def arguments(image):
    """The arguments for a boot of image; the plugin is built beside it."""
    out = os.path.dirname(image)
    plugin = os.path.join(out, "qemu_alignment.so")
    own = "%s.%d" % (plugin, os.getpid())  # two lanes of one tree may build at once
    subprocess.run(["cc", "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-fPIC",
                    "-shared", SOURCE, "-o", own], check=True)
    os.replace(own, plugin)
    return ["-plugin", plugin]
