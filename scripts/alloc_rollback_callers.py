#!/usr/bin/env python3
"""Caller frames each alloc-rollback point must be stopped under.

The #1348 red land: scheduled_process_alloc_finish moved from
address_space_ensure_root to address_space_ensure_root_owned, the old
function stayed for another caller, and the lane forced the refusal in that
other caller. A name check cannot see that; this one compares the stopped
frame chain with the chain the point is meant to fail, before forcing.

Sourced by scripts/run_kernel_alloc_rollback_qemutest.sh, it defines the GDB
command `alloc-rollback-expect-callers POINT`. The pure comparison is
checked on the host by scripts/check_alloc_rollback_callers.py.
"""

# point id -> callers, innermost first, starting at frame 1. An `inline fn`
# is listed like any other: the lane runs the debug image, which keeps its
# frame (lib/llvm_gen.ml adds alwaysinline only without debug info).
EXPECTED_CALLERS = {
    6: ("address_space_ensure_root_owned", "process_root_acquire",
        "scheduled_process_alloc_resources", "scheduled_process_alloc_finish"),
}


def caller_mismatch(actual, expected):
    """None when actual (frame 1 outward) starts with expected, else why."""
    actual = tuple(actual[:len(expected)])
    if actual == tuple(expected):
        return None
    return (f"stopped under {' <- '.join(actual) or 'nothing'}, "
            f"expected {' <- '.join(expected)}")


try:
    import gdb
except ImportError:
    gdb = None

if gdb is not None:
    class ExpectCallers(gdb.Command):
        """alloc-rollback-expect-callers POINT: refuse a wrong caller."""

        def __init__(self):
            super().__init__("alloc-rollback-expect-callers", gdb.COMMAND_USER)

        def invoke(self, argument, from_tty):
            point = int(argument)
            expected = EXPECTED_CALLERS[point]
            names = []
            frame = gdb.selected_frame().older()
            while frame is not None and len(names) < len(expected):
                names.append(frame.name() or "??")
                frame = frame.older()
            why = caller_mismatch(names, expected)
            if why is not None:
                raise gdb.GdbError(
                    f"alloc-rollback: wrong caller at point {point}: {why}")
            gdb.write(f"alloc-rollback: callers ok point={point}\n")

    ExpectCallers()
