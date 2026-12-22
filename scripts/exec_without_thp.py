#!/usr/bin/env python3
"""Replace this process by COMMAND with transparent huge pages switched off.

Every guest starts through this, from scripts/qemu.sh (GitHub issue #1946). QEMU
asks for huge pages (MADV_HUGEPAGE) for the guest's RAM and for the buffer it
translates code into, so a vCPU thread's first touch of either may make the
host compact memory inside that page fault. When the host is short of free
2 MiB blocks one such fault was measured at 302 ms of the vCPU's own CPU
time, before the core's first instruction, while the guest's clock, which is
host time, ran on. With huge pages off the same boots, interleaved on the
same host, never spent more than 6 ms. No wait inside the guest can see the
difference between that and a core that does not start.

prctl(PR_SET_THP_DISABLE) covers this process and what it execs, nothing else
on the host, and needs no privilege.

Usage: exec_without_thp.py COMMAND [ARG...]
"""

import ctypes
import os
import sys

PR_SET_THP_DISABLE = 41


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: exec_without_thp.py COMMAND [ARG...]", file=sys.stderr)
        return 2
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(PR_SET_THP_DISABLE, 1, 0, 0, 0) != 0:
        print("error: prctl(PR_SET_THP_DISABLE): "
              f"{os.strerror(ctypes.get_errno())}", file=sys.stderr)
        return 1
    try:
        os.execvp(sys.argv[1], sys.argv[1:])
    except OSError as error:
        print(f"error: {sys.argv[1]}: {error.strerror}", file=sys.stderr)
        return 127


if __name__ == "__main__":
    sys.exit(main())
