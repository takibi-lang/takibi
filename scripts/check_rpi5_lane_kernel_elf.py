#!/usr/bin/env python3
"""Every RPi5 board lane builds kernel/build/rpi5/kernel.elf first.

scripts/rpi5_jtag_reset.sh reads that ELF's symbols. A lane whose
prerequisites do not build it works in a tree that has built the kernel before
and fails at reset in a fresh one (kernelcheck-gem-tx-rpi5 did). This reads the
Makefile as text: from each kernelcheck*rpi5* target it follows prerequisites
and the targets a recipe hands to $(MAKE), and requires $(KERNEL_RPI5_ELF)
among them.
"""

import re
import sys
from pathlib import Path

from pass_line import report_pass

MAKEFILE = Path(__file__).resolve().parent.parent / "Makefile"
GOAL = "$(KERNEL_RPI5_ELF)"
LANE = re.compile(r"kernelcheck[\w-]*rpi5[\w-]*")
TOKEN = re.compile(r"\$\([^()]*\)[^\s$]*|[^\s$]+")


def graph(text):
    """Target to what it needs: prerequisites and recipe $(MAKE) targets."""
    edges, targets = {}, []
    for line in text.replace("\\\n", " ").split("\n"):
        if line.startswith("\t"):
            if "$(MAKE)" in line:
                needed = TOKEN.findall(line.split("$(MAKE)", 1)[1])
                for target in targets:
                    edges[target].update(needed)
            continue
        rule = re.match(r"([^\s#=][^:=#]*?)::?(?!=)([^=]*)$", line.split("#", 1)[0])
        if rule is None:
            if line.strip() and not line.startswith("#"):
                targets = []
            continue
        targets = TOKEN.findall(rule.group(1))
        needed = TOKEN.findall(rule.group(2).replace("|", " "))
        for target in targets:
            edges.setdefault(target, set()).update(needed)
    return edges


def lanes_without_elf(text):
    edges = graph(text)
    lanes = sorted(name for name in edges if LANE.fullmatch(name))
    missing = []
    for lane in lanes:
        seen, stack = set(), [lane]
        while stack:
            node = stack.pop()
            if node not in seen:
                seen.add(node)
                stack.extend(edges.get(node, ()))
        if GOAL not in seen:
            missing.append(lane)
    return lanes, missing


def main():
    text = MAKEFILE.read_text(encoding="ascii")
    lanes, missing = lanes_without_elf(text)
    for lane in missing:
        print(f"FAIL rpi5-lane-kernel-elf: {lane} does not build {GOAL}, which "
              "scripts/rpi5_jtag_reset.sh reads", file=sys.stderr)
    if missing:
        return 1
    if "kernelcheck-gem-tx-rpi5" not in lanes:
        print("FAIL rpi5-lane-kernel-elf: the lanes were not read", file=sys.stderr)
        return 1
    # Control: without the gem-tx prerequisite both gem-tx lanes are named.
    broken = text.replace("$(KERNEL_GEM_TX_ELFS) $(KERNEL_RPI5_ELF)",
                          "$(KERNEL_GEM_TX_ELFS)")
    expected = ["kernelcheck-gem-tx-irq-rpi5", "kernelcheck-gem-tx-rpi5"]
    if broken == text or lanes_without_elf(broken)[1] != expected:
        print("FAIL rpi5-lane-kernel-elf: the control without the prerequisite "
              "was not refused", file=sys.stderr)
        return 1
    report_pass("rpi5-lane-kernel-elf",
                f"{len(lanes)} RPi5 board lanes build the ELF that the reset reads",
                lanes=len(lanes))
    return 0


if __name__ == "__main__":
    sys.exit(main())
