#!/usr/bin/env python3
"""Every fault of riscv32-core-qemu-controls still applies to the sources.

Defect D5100: allcheck runs riscv32-core-qemu but not its controls, so a
change of the kernel text that a control replaces was seen only when the
controls were next run by hand. This builds and boots nothing."""

import sys

import run_riscv32_core_qemutest as lane
from pass_line import CaseCount, report_pass


def stale(plants):
    found = []
    for name, files in plants:
        try:
            lane.planted_texts(files)
        except SystemExit as refusal:
            found.append("%s: %s" % (name, refusal))
    return found


def main():
    plants = lane.all_plants()
    errors = stale(plants)
    # Controls: a text that is gone, and one that is there more than once.
    cases = CaseCount()
    for text in ("no such text in the kernel", "fn ",
                 lane.call_of("no_such_function"), lane.call_of("uart_puts")):
        cases.note()
        if not stale([("control", {lane.MAIN: (text, "")})]):
            errors.append("control: %r was accepted" % text)
    for error in errors:
        print("ERROR riscv32-core-plants: " + error, file=sys.stderr)
    if errors:
        return 1
    report_pass("riscv32-core-plants", "each planted fault of "
                "riscv32-core-qemu-controls replaces a text that is in its "
                "file exactly once", plants=len(plants), controls=cases.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
