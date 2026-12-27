# Stop the real busy worker between its exit reply and exit syscall. A pending
# timer reschedule must preserve peer placement until the stack is released.
import os
import signal
import threading
import time

import gdb

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gdb_progress import (DONE, QUIET, all_threads,  # noqa: E402
                          continue_by_ticks)

# GitHub issue #867: each boundary is reached within the ticks every vCPU
# takes (scripts/gdb_progress.py), about a minute of guest time at 64 Hz;
# KERNEL_PEER_EXIT_TIMEOUT is only the host-time cap over the whole step.
STEP_TICKS = 64 * 60


def current_record(cpu):
    execution = gdb.parse_and_eval("execution_state")[cpu]
    if not bool(execution["current_live"]):
        return None
    return record_for_handle(execution["current_handle"])


def record_for_handle(handle):
    # GitHub issue #745: a process handle's slot reference is a RegionHeld,
    # and a RegionPool slot is the record itself.
    slot = int(handle["pool_index"]["address"])
    if slot == 0:
        return None
    record_type = gdb.lookup_type("struct ProcessRecord")
    return gdb.Value(slot).cast(record_type.pointer()).dereference()


class PeerExitBoundary(gdb.Breakpoint):
    def __init__(self, name, reply):
        super().__init__(name)
        self.reply = reply
        self.reached = False
        self.cpu = 0

    def stop(self):
        pair = gdb.parse_and_eval("workload_busy_pair")
        cpu = gdb.selected_thread().num - 1
        if int(pair["peer_exit_cpu"]["value"]) == 0 or bool(pair["peer_exit_reported"]["value"]):
            return False
        expected = 2 if self.reply else 93
        if int(gdb.parse_and_eval("$x1")) != expected:
            return False
        record = current_record(cpu)
        if record is None or int(record["fixed"]["pid"]) != int(pair["peer_exit_pid"]["value"]):
            return False
        self.reached = True
        self.cpu = cpu
        return True


def uart_bytes():
    """How much the guest has written to its UART log so far, or None when
    the runner names no log."""
    path = os.environ.get("KERNEL_PEER_EXIT_UART_LOG")
    if not path:
        return None
    try:
        return os.path.getsize(path)
    except OSError:
        return 0


def reach(boundary, reservations=(), renew_on_output=False):
    threads = all_threads()
    # A deliberate reservation stop may occur before every CPU has taken
    # another tick. It is progress only once for each captured claim.
    def captured_reservations():
        return sum(reservation.reached for reservation in reservations)

    # GitHub issue #1855: under TCG without icount the scheduler tick
    # follows host time, not guest work. The first stage spans the whole
    # init.sh run and the busy pair (about 50 s of host time idle), so one
    # STEP_TICKS window ended QUIET on a loaded host while the boot was still
    # writing its UART. With renew_on_output, a window in which the guest
    # wrote UART output starts another one: QUIET then means STEP_TICKS ticks
    # on every vCPU with neither the boundary nor any guest output. The host
    # time cap still bounds the whole stage.
    cap = float(os.environ["KERNEL_PEER_EXIT_TIMEOUT"])
    started = time.monotonic()
    windows = 0
    while True:
        written = uart_bytes() if renew_on_output else None
        # gdb-stage-span: the armed stage spans init.sh and the busy pair, so it renews while the guest writes UART (#1855)
        outcome, ticks = continue_by_ticks(
            lambda: boundary.reached, threads, STEP_TICKS,
            cap_seconds=max(cap - (time.monotonic() - started), 0.0),
            intermediate=captured_reservations if reservations else None)
        windows += 1
        if outcome != QUIET or written is None or uart_bytes() <= written:
            break
        print(f"peer exit window {windows}: {ticks} ticks, guest UART advanced; "
              "renewing", flush=True)
    if outcome == DONE:
        return
    if outcome == QUIET:
        raise gdb.GdbError(f"peer exit boundary was not reached within {ticks} "
                           "ticks on every vCPU"
                           + (" with no guest UART output" if renew_on_output
                              and uart_bytes() is not None else ""))
    raise gdb.GdbError("inconclusive: the guest stalled (a slice in which some "
                       "vCPU took no scheduler tick, or the host-time cap) "
                       "before the peer exit boundary was reached")


class PeerExitArmed(gdb.Breakpoint):
    # GitHub issue #876: arm the syscall-return breakpoint only once the
    # kernel has chosen the peer that will exit. A conditional breakpoint on
    # kernel_syscall_resume_return for the whole boot stopped the VM for a
    # Python round trip on every syscall return on every core, stretching
    # the guest against the host net peer's wall-clock budgets. Before
    # peer_exit_cpu is written, PeerExitBoundary.stop refuses every hit
    # anyway, so waiting for that write first drops no stop the check uses.
    def __init__(self):
        super().__init__("workload_busy_pair.peer_exit_cpu.value",
                         gdb.BP_WATCHPOINT, gdb.WP_WRITE)
        self.reached = False

    def stop(self):
        if int(gdb.parse_and_eval("workload_busy_pair.peer_exit_cpu.value")) == 0:
            return False
        self.reached = True
        return True


class ProcessReservation(gdb.Breakpoint):
    # At the ASID preparation entry the run lock is released, but current
    # still names the outgoing process. Read the already-spilled owner in
    # the caller so the probe needs no instruction offset.
    def __init__(self, path):
        super().__init__("process_image_prepare_activation",
                         type=gdb.BP_HARDWARE_BREAKPOINT, temporary=True)
        self.path = path
        self.observed = None
        self.reached = False

    def stop(self):
        caller = gdb.newest_frame().older()
        if caller is None:
            return False
        expected = f"kernel_process_{self.path}_reserved"
        if self.path == "exit" and caller.name() == "kernel_process_exit_prepare_claimed":
            if caller.older() is None or caller.older().name() != expected:
                return False
        elif caller.name() != expected:
            return False
        cpu = gdb.selected_thread().num - 1
        current = current_record(cpu)
        if current is None:
            return False
        successor = record_for_handle(caller.read_var("owner"))
        if successor is None:
            return False
        incoming = int(successor["fixed"]["pid"])
        outgoing = int(current["fixed"]["pid"])
        if not incoming or not outgoing or outgoing == incoming:
            return False
        claim = int(gdb.parse_and_eval("kernel_process_claim")[cpu]["pid"]["value"])
        self.observed = (cpu, outgoing, incoming, claim)
        self.reached = True
        return True

    def verify(self):
        if self.observed is None:
            raise gdb.GdbError(f"no {self.path} reservation observed before peer exit")
        cpu, outgoing, incoming, claim = self.observed
        if incoming != claim:
            raise gdb.GdbError(f"cpu {cpu} switching from {outgoing} to {incoming} "
                               f"published claim {claim}")
        print(f"PASS kernel/qemu {self.path} claim: cpu={cpu} current={outgoing} "
              f"incoming={incoming} claim={claim}")


reservations = (ProcessReservation("schedule"), ProcessReservation("block"))
armed = PeerExitArmed()
reach(armed, reservations, renew_on_output=True)
armed.delete()
for reservation in reservations:
    reservation.verify()
reply = PeerExitBoundary("kernel_syscall_resume_return", True)
reach(reply)
record = current_record(reply.cpu)
if os.environ.get("KERNEL_PEER_EXIT_CONTROL") == "unpin":
    # Negative control: restore the formerly wide mask at the real reply.
    gdb.execute(f"set ((struct ProcessRecord *){int(record.address)})"
                "->schedule.part.affinity_mask = 3")
mask = int(record["schedule"]["part"]["affinity_mask"])
if reply.cpu == 0 or mask != 1 << reply.cpu:
    raise gdb.GdbError("armed peer exit still permits migration before exit syscall")
# Exercise the syscall-return scheduling path in this exact reply window.
gdb.execute(f"set execution_state[{reply.cpu}].reschedule_pending.value = 1")
reply.delete()
exit_call = PeerExitBoundary("kernel_syscall_dispatch", False)
reach(exit_call)
if exit_call.cpu != reply.cpu:
    raise gdb.GdbError("armed peer exit migrated after its reply")
exit_call.delete()
print("PASS kernel/qemu peer-exit: a pending reschedule preserved peer placement from reply to exit syscall")

# The named worker is now entering exit on its pinned CPU. Sample the
# successor at the real activation-preparation boundary.
exit_reservation = ProcessReservation("exit")
reach(exit_reservation)
exit_reservation.verify()


class ExitClaimReturn(gdb.FinishBreakpoint):
    def __init__(self, frame):
        super().__init__(frame, internal=True)
        self.reached = False

    def stop(self):
        self.reached = True
        return True


preparation = gdb.newest_frame().older()
if preparation is None or preparation.name() != "kernel_process_exit_prepare_claimed":
    raise gdb.GdbError("exit claim has no preparation boundary to check")
exit_return = ExitClaimReturn(preparation)
reach(exit_return)
cpu = exit_reservation.observed[0]
if int(gdb.parse_and_eval("kernel_process_claim")[cpu]["pid"]["value"]) != 0:
    raise gdb.GdbError(f"cpu {cpu} retained its exit claim after ASID preparation")
print(f"PASS kernel/qemu exit claim cleared: cpu={cpu}")
