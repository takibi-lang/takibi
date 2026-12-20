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
"""

WAITING = b"[lease] waiting"
GOT = b"[lease] got "


def lease_pending(transcript: bytes) -> bool:
    return transcript.rfind(WAITING) > transcript.rfind(GOT)


def timed_out_waiting(transcript: bytes) -> str | None:
    """The failure to report in place of a boot timeout, or None."""
    if not lease_pending(transcript):
        return None
    return ("timed out waiting for the vCPU lease: QEMU never started "
            "(see the [lease] lines for who held the budget)")
