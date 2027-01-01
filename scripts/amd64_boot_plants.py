"""The planted controls of the AMD64 boot image: of its event wait cases
(GitHub issue #2809, the cases of #2700 in
kernel/arch/amd64/boot/event_check.tkb) and of the read-only text in its
direct map (#2806).

Each plant is one edit of one source file under kernel/arch/amd64 that one
case, or the runner's table check, must report. build() makes a tree in which that directory is a copy with
the edit and every other kernel path a link, and runs the image's compile
command there, so that confinement and the execution model judge the planted
files by their own paths; the runner boots the result
(run_amd64_boot_qemutest.py).

The planted compile runs none of the checks of a linked image: the compile of
the unplanted tree is where those hold. A plant empties a body rather than
removing a call, so that the planted tree passes the unused-function check.
"""

from __future__ import annotations

import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

ARCH = "kernel/arch/amd64"
CASES = ("notified before", "asleep until an interrupt",
         "interrupted before", "pending at sti_hlt")


@dataclass(frozen=True)
class Plant:
    name: str
    # The case of CASES that must report the edit.
    case: str
    # Below ARCH; NEEDLE stands in it once.
    source: str
    needle: str
    planted: str
    # The case does not print FAIL: the CPU halts in it and stays halted.
    hangs: bool = False


PLANTS = (
    Plant("notify-sets-nothing", "notified before", "kernel/event_wait.tkb",
          "fn arch_event_notify() {\n"
          "    atomic_word_store(&amd64_event_pending, 1);\n",
          "fn arch_event_notify() {\n"),
    Plant("wait-never-clears", "asleep until an interrupt",
          "kernel/event_wait.tkb",
          "    atomic_word_store(&amd64_event_pending, 0);\n", ""),
    Plant("no-trap-return-hook", "interrupted before", "kernel/event_wait.tkb",
          "inline fn amd64_event_trap_return() {\n"
          "    atomic_word_store(&amd64_event_pending, 1);\n",
          "inline fn amd64_event_trap_return() {\n"),
    Plant("sti-before-the-pair", "pending at sti_hlt", "boot/event_check.tkb",
          "    sti_hlt();\n", "    sti_irq();\n    sti_hlt();\n", hangs=True),
)

# No event wait case: the runner judges the planted guest's page tables. The
# range that the direct map may not write is made empty (GitHub issue #2806).
UNSEALED_TEXT = Plant(
    "direct-map-unsealed", "", "boot/tables.tkb",
    "(layout.rodata_end - base + load_physical) as u64);",
    "(layout.text_start - base + load_physical) as u64);")


def planted_text(text: str, plant: Plant) -> str:
    found = text.count(plant.needle)
    if found != 1:
        raise ValueError(f"plant {plant.name}: its text stands {found} times "
                         f"in {ARCH}/{plant.source}, not once")
    return text.replace(plant.needle, plant.planted)


def run(command: list[str], cwd: Path | None = None) -> None:
    done = subprocess.run(command, cwd=cwd, capture_output=True, text=True)
    if done.returncode != 0:
        sys.stderr.write(done.stdout + done.stderr)
        raise ValueError(f"{command[0]} exited {done.returncode}")


def planted_tree(plant: Plant, root: Path) -> None:
    """Below ROOT, the kernel tree with ARCH copied and PLANT's edit in it.
    The build directory is left out."""
    parts = Path(ARCH).parts
    for depth in range(1, len(parts)):
        here = Path(*parts[:depth])
        (root / here).mkdir(parents=True)
        for entry in sorted(here.iterdir()):
            if entry.name not in (parts[depth], "build"):
                (root / entry).symlink_to(entry.resolve())
    shutil.copytree(ARCH, root / ARCH)
    source = root / ARCH / plant.source
    source.write_text(planted_text(source.read_text(), plant))


def build(plant: Plant, work: Path, assembled: list[Path],
          compiler: list[str]) -> tuple[Path, Path]:
    """The ELF file and the EFI image of PLANT, below WORK. ASSEMBLED and
    COMPILER are those of the unplanted image: its assembly objects, the
    entry first, and its compile command without -o, the compiler by an
    absolute path."""
    root = work / "root"
    planted_tree(plant, root)
    obj, elf, efi = work / "main.o", work / "kernel.elf", work / "takibi.efi"
    run([*compiler, "-o", str(obj)], cwd=root)
    run(["ld.lld-20", "-static", "-nostdlib", "-T",
         str(root / ARCH / "boot" / "link.ld"), str(assembled[0]), str(obj),
         *map(str, assembled[1:]), "-o", str(elf)])
    run([sys.executable, "scripts/build_amd64_boot_image.py", str(elf),
         str(efi)])
    return elf, efi
