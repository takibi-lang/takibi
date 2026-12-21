"""Whether a console transcript shows its runner still waiting for vCPUs.

GitHub issue #719: the shell runners (run_kernel_shell_qemu.sh) take their
vCPU lease after the driver reading their terminal has started its boot
deadline. At four vCPUs a busy host makes that wait long enough to spend the
whole deadline before QEMU starts, reported as "the shell never became
ready". scripts/vcpu_lease.sh prints a `[lease] waiting` line whenever it
waits and `[lease] got` once it holds the slots; a driver restarts its boot
deadline while the first is the newer. scripts/resource_lease.sh prints the
same pair around a board or suite wait (#1944: it printed only the first, so
after one board wait every deadline restarted for the rest of the run). The
lease has its own timeout, so the
wait stays bounded.

GitHub issue #1981: a wait is pending only while the waiting line is the last
thing in the transcript. Any later byte -- a got line, the land wait's
"finished" line, the runner's own output or the guest's -- means the runner
moved on, so a grant line that is missing (#1944, #1943) or worded
differently can no longer restart a deadline for the rest of the run. A
waiting line still being written (no newline yet) is pending. The vCPU
queue's "[lease] queued" line is a wait too.
"""

WAITING = b"[lease] waiting"
QUEUED = b"[lease] queued"


def lease_pending(transcript: bytes) -> bool:
    start = max(transcript.rfind(WAITING), transcript.rfind(QUEUED))
    if start < 0:
        return False
    end = transcript.find(b"\n", start)
    return end < 0 or not bytes(transcript[end + 1:]).strip()


def timed_out_waiting(transcript: bytes) -> str | None:
    """The failure to report in place of a boot timeout, or None."""
    if not lease_pending(transcript):
        return None
    return ("timed out waiting for the vCPU lease: QEMU never started "
            "(see the [lease] lines for who held the budget)")
