#!/usr/bin/env python3
"""takibi-park-threads can find the idle loop's `wfi` in the debug kernel.

The staged QEMU lanes park every vCPU they do not run at that instruction
before they write anything (scripts/kernel_gdb_stage.py, GitHub issue #795).
Where it sits is the linked kernel's business: a -g build keeps
`inline fn idle_wait` a function of its own, so when the idle loop began to
wait through it the helper found no `wfi` in kernel_idle_loop, gdb went on
to the next command, and concurrent_fault hung again only when a frozen vCPU
happened to hold a lock. This asks the helper on the linked debug kernel, at
build time.

Usage: buildcheck_gdb_park_target.py <kernel-debug.elf>
"""

import pathlib
import re
import subprocess
import sys

from pass_line import report_pass

STAGE = pathlib.Path(__file__).resolve().parent / "kernel_gdb_stage.py"
# What the lanes hand takibi-park-threads.
IDLE_LOOP = "kernel_idle_loop"
# Waits nowhere itself and calls no idle_wait: the control.
NOT_A_WAIT = "kernel_idle_boot_reenter"


def park_target(elf: str, function: str):
    """The address the helper would park at, or None with what gdb said."""
    run = subprocess.run(
        ["gdb-multiarch", "-q", "-batch", elf, "-ex", f"source {STAGE}",
         "-ex", f"python print('park-target %#x' % _wfi_address('{function}'))"],
        capture_output=True, text=True, timeout=120, check=False)
    found = re.search(r"^park-target (0x[0-9a-f]+)$", run.stdout, re.M)
    return (found.group(1) if found else None), run.stdout + run.stderr


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    elf = sys.argv[1]
    lookups = {function: park_target(elf, function)
               for function in (IDLE_LOOP, NOT_A_WAIT)}
    address, said = lookups[IDLE_LOOP]
    if address is None:
        print(f"FAIL gdb-park-target: takibi-park-threads cannot find where to "
              f"park a vCPU in {IDLE_LOOP} of {elf}:\n{said}", file=sys.stderr)
        return 1
    control, said = lookups[NOT_A_WAIT]
    if control is not None:
        print(f"FAIL gdb-park-target: the lookup answered {control} for "
              f"{NOT_A_WAIT}, which waits nowhere, so it proves nothing:\n{said}",
              file=sys.stderr)
        return 1
    report_pass("gdb-park-target",
                f"{IDLE_LOOP}'s wait is at {address}, and {NOT_A_WAIT} has none",
                lookups=len(lookups))
    return 0


if __name__ == "__main__":
    sys.exit(main())
