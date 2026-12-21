#!/usr/bin/env python3
"""GitHub issue #1957 slice 2a: the shrink-only list of ppoll/pselect6 rows
that still differ from Linux.

/bin/signal-boundary prints one "boundary: poll-linux <rule>: ..." row per
user-visible Linux rule (fs/select.c, kernel/signal.c), "as Linux" or
"differs from Linux (xfail #1957)". The common view pins which, so a row
that starts to match turns the QEMU lane red until its view line changes.
This check pins the differing rows to XFAIL below: a differing row not on
the list is refused (the list does not grow), and a listed row the view no
longer marks differing is refused as stale (remove it, the list shrinks).
"""
import sys

from pass_line import report_pass

VIEW = "kernel/tests/common/views/signal_boundary.expected"
MARK = ": differs from Linux (xfail #1957)"
PREFIX = "boundary: poll-linux "

# Each entry names the slice that removes it.
XFAIL = (
    # A ppoll sigmask with descriptors is EINVAL until the mask is applied
    # for the wait: slice 2b's interruptible in-place sleep (#1957, #1225).
    "ready count beats a pending signal, old mask back at once",
    "pending signal beats the timeout, handler under the ppoll mask",
    "ppoll mask: EINTR runs the handler, then the old mask",
    # pselect6 is not implemented; the row is not issued (#1957).
    "pselect6: EBADF leaves the sets, 0 clears them",
)


def main() -> int:
    rows = [line.rstrip("\n") for line in open(VIEW, encoding="ascii")
            if line.startswith(PREFIX)]
    if not rows:
        print(f"poll-linux-xfail: FAIL {VIEW} has no poll-linux rows")
        return 1
    differing = {row[len(PREFIX):-len(MARK)] for row in rows if row.endswith(MARK)}
    listed = set(XFAIL)
    failed = False
    for rule in sorted(differing - listed):
        print(f"poll-linux-xfail: FAIL '{rule}' differs from Linux but is not on "
              "the expected-fail list, which only shrinks (#1957)")
        failed = True
    for rule in sorted(listed - differing):
        print(f"poll-linux-xfail: FAIL '{rule}' is listed but the view no longer "
              "marks it differing: remove it from XFAIL")
        failed = True
    if len(XFAIL) != len(listed):
        print("poll-linux-xfail: FAIL duplicate XFAIL entry")
        failed = True
    if failed:
        return 1
    report_pass("poll-linux-xfail",
                f"{len(rows)} Linux-conformance rows, "
                f"{len(XFAIL)} expected-fail (#1957)",
                rows=len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
