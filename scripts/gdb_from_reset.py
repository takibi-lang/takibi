"""GitHub issue #2752: a gdb check that must see the boot attaches before it.

QEMU's UART chardev with `wait=on` starts the guest the moment the check
connects to it, and the check attaches gdb afterwards. On a loaded host the
guest gets past core 1's bring-up, or past the whole boot, in between: the
check's breakpoints then never stop it, or stop it in another core's wait.
So the runner of such a check starts QEMU with `-S`, and the check attaches
with attach_from_reset(), which refuses a guest that has already run.
"""

import re

import gdb

from gdb_progress import DONE, continue_by_ticks

# Core 0 takes no tick before main; reaching it takes far less than one slice.
STEP_TICKS = 64


def attach_from_reset(port: str) -> None:
    """Attach to the stub on `port` and require the guest to be at its reset."""
    gdb.execute(f"target remote :{port}")
    files = gdb.execute("info files", to_string=True)
    entry = int(re.search(r"Entry point: (0x[0-9a-f]+)", files).group(1), 16)
    pc = int(gdb.parse_and_eval("(unsigned long)$pc"))
    if pc != entry:
        raise RuntimeError(f"the guest ran before gdb attached: core 0 is at "
                           f"{pc:#x}, not at the entry {entry:#x} (QEMU needs -S)")


def run_to_main() -> None:
    """Run a guest at its reset to `main`, where the boot has cleared .bss:
    a value written to a kernel variable stays from here on."""
    at_main = gdb.Breakpoint("main", internal=True)
    # gdb-stage-span: starts at reset; only the entry code runs before main
    outcome, _ = continue_by_ticks(lambda: at_main.hit_count > 0, (1,), STEP_TICKS)
    at_main.delete()
    if outcome != DONE:
        raise RuntimeError("inconclusive: the guest did not reach main")
