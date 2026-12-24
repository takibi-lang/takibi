"""GitHub issue #632: an exec that needs an ASID rollover and cannot stop the world.

Runs inside gdb-multiarch (`gdb -batch -x`), started by
scripts/run_kernel_affinity_gdb_qemutest.sh with
KERNEL_QEMU_AFFINITY_GDB_MODE=rollover, which launches QEMU and the network
peer and passes the ports and paths in the environment.

kernel_process_activate_stable_root is where exec (and the boot fixtures)
switch to a new address space. When the ASID counter is exhausted, it has to
stop every other core to roll it over. If another core already holds the
stop, `world_stop_begin` answers Busy, and it answered Partial when a core
did not acknowledge in time. Both used to fail-stop the whole kernel. #584's
long churn run hit that on RPi5, 2 runs in 2, at the counter's first wrap
under a real workload -- and not in a run of the same length without a
debugger stop, which is why a rate is no regression test here.

This makes the answer happen on purpose. gdb sets the debugger-owned
`kernel_process_rollover_busy_injections` to BUSY_STOPS and detaches. The
next stable activation then finds the counter exhausted and meets that many
Busy answers before it stops the world for real, which is exactly what it
would meet while another core's rollover held the stop. The repaired kernel
retries, rolls over, prints how many Busy answers it waited out, and the boot
goes on to finish. The kernel that fail-stopped prints an oops instead.

GitHub issue #2026, the third answer: the prepare succeeded, and another core
finished a rollover before the commit. In up to COMMIT_ROLLS commits of each
caller, until the boot's shell is there, gdb advances the generation at the commit's entry, which is all that the commit
can see of such a rollover; no number is given out twice, because the
counter is left alone. Every caller has to prepare again, or give the process
back with the outgoing one still Running. The kernel that took the answer for
an error stopped in the first one that keeps its process.

GitHub issue #1946, staged first in the same boot because gdb is attached
before the secondaries start: core 0 waits up to one second of wall time for
core 1 to report, for its first tick, and for a tick while core 0's IRQs are
masked. Under QEMU core 0 itself can lose that second. In each of the three
waits gdb holds core 0 between its read of the awaited word and its read of
the clock while core 1 alone takes HOLD_TICKS ticks, more than the deadline.
A wait that then trusts the clock over the word reports `core1 failed` or
`core1 idle but no ticks` for a core that started and ticks.
"""

import os
import socket
import threading
import time
import sys
from pathlib import Path

import gdb

sys.path.insert(0, str(Path(__file__).resolve().parent))
from progress_timeout import ProgressTimeout  # noqa: E402
from await_timing import AwaitTiming  # noqa: E402
from gdb_progress import DONE, QUIET, continue_by_ticks  # noqa: E402


SERIAL_PORT = int(os.environ["AFFINITY_GDB_SERIAL_PORT"])
UART_LOG = os.environ["AFFINITY_GDB_UART_LOG"]
VERDICT = os.environ["AFFINITY_GDB_VERDICT"]
INIT_LISTENER = os.environ["AFFINITY_GDB_INIT_LISTENER"]
NETWORK_READY = os.environ["AFFINITY_GDB_NETWORK_READY"]
BOOT_TIMEOUT = float(os.environ.get("AFFINITY_GDB_BOOT_TIMEOUT", "120"))
BATCH_CEILING = float(os.environ.get("GDB_BATCH_TIMEOUT", "600")) - 10.0

LABEL = "kernel/qemu affinity-rollover"
BUSY_STOPS = 2
RETRIED = (b"asid rollover: activation retried %d busy world stops, "
           b"then rolled over\n" % BUSY_STOPS)
# The fork child's first activation, kernel_process_activate_current_root:
# the path #584's run met next, once the exec path retried.
CLONE_RETRIED = (b"asid rollover: clone activation retried %d busy world "
                 b"stops, then rolled over\n" % BUSY_STOPS)
# The boot reached the persistent shell after the injection was spent:
# every later exec activated too.
BOOT_DONE = b"interactive shell: uart blocked\n"
FAILED = b"oops: "
CORE1 = b"smp bringup: core1 "
CORE1_OK = CORE1 + b"psci+el1+takibi+own-timer ok\n"
# The kernel ticks 64 times a second, so this many of core 1's ticks are longer
# than the one-second deadlines core 0 waits under.
HOLD_TICKS = 120
STEP_TICKS = 3000
CORE0_THREAD, CORE1_THREAD = 1, 2
# What core 0 reads in each wait, the function that waits, and the call the
# wait's own reads follow (the masked window's come after disable_irq).
WAITS = (
    ("started", "kernel_secondary_boot_state_value_for",
     "kernel_secondary_boot_await", None, 1),
    ("first tick", "secondary_tick_value_for",
     "secondary_ticks_independent_for", None, 2),
    ("masked tick", "secondary_tick_value_for",
     "secondary_ticks_independent_for", "disable_irq", 2),
)

# Who commits an activation, and through which function. Each one meets a
# generation that moved after its prepare, up to COMMIT_ROLLS times and at least
# once: the first ones come from the boot's fixtures, and the scheduler's and
# the blocking switch are rare once the machine is idle.
COMMIT_ROLLS = 8
COMMITS = {
    "process_image_commit_current_activation": (
        "kernel_process_activate_stable_root",
        "kernel_process_activate_current_root"),
    "process_image_commit_activation": (
        "kernel_process_secondary_start_reserved",
        "kernel_process_schedule_reserved",
        "kernel_process_block_reserved",
        "kernel_process_exit_reserved"),
}

output = bytearray()
output_lock = threading.Lock()
capture_timeout = None


def observe_chunk(chunk):
    with output_lock:
        output.extend(chunk)
        if chunk and capture_timeout is not None:
            capture_timeout.observe(time.monotonic())
        return bytes(output)


def verdict(ok: bool, message: str) -> None:
    line = f"{'PASS' if ok else 'FAIL'} {LABEL}: {message}"
    print(line, flush=True)
    with open(VERDICT, "w", encoding="ascii") as handle:
        handle.write(line + "\n")


def connect(deadline: float) -> socket.socket:
    last = None
    while time.monotonic() < deadline:
        try:
            return socket.create_connection(("127.0.0.1", SERIAL_PORT), timeout=1)
        except OSError as error:
            last = error
            time.sleep(0.1)
    raise RuntimeError(f"could not reach the UART on port {SERIAL_PORT}: {last}")


def reader(connection: socket.socket) -> None:
    # The ash lane's two handshakes, for the same network peer.
    published_init = False
    published_network = False
    connection.settimeout(0.2)
    with open(UART_LOG, "wb") as log:
        while True:
            try:
                chunk = connection.recv(4096)
            except socket.timeout:
                continue
            except OSError:
                return
            if not chunk:
                return
            log.write(chunk)
            log.flush()
            text = observe_chunk(chunk)
            if (not published_init and
                    b"linux socket: listener ready port=8080\n" in text):
                open(INIT_LISTENER, "w").close()
                published_init = True
            if not published_network and b"virtio net: link ready " in text:
                open(NETWORK_READY, "w").close()
                published_network = True


class CallFrom(gdb.Breakpoint):
    """Stops core 0 at its `nth` call of `callee` made by `caller`."""

    def __init__(self, callee: str, caller: str, nth: int = 1):
        super().__init__(callee, internal=True)
        self.caller, self.left, self.returns_to = caller, nth, 0

    def stop(self) -> bool:
        if gdb.selected_thread().num != CORE0_THREAD:
            return False
        returns_to = int(gdb.parse_and_eval("$x30"))
        where = gdb.execute(f"info symbol {returns_to:#x}", to_string=True)
        if where.split(" ")[0] != self.caller:
            return False
        self.left -= 1
        self.returns_to = returns_to
        return self.left == 0


class ReturnTo(gdb.Breakpoint):
    """Stops core 0 at one address."""

    def __init__(self, address: int):
        super().__init__(f"*{address:#x}", internal=True)
        self.reached = False

    def stop(self) -> bool:
        self.reached = gdb.selected_thread().num == CORE0_THREAD
        return self.reached


class RolledOverCommit(gdb.Breakpoint):
    """Advances the ASID generation at the first commits of each caller."""

    rolls: dict[str, int] = {name: 0 for callers in COMMITS.values()
                             for name in callers}

    def __init__(self, commit: str):
        super().__init__(commit, internal=True)

    def stop(self) -> bool:
        where = gdb.execute(f"info symbol {int(gdb.parse_and_eval('$x30')):#x}",
                            to_string=True).split(" ")[0]
        if self.rolls.get(where, COMMIT_ROLLS) < COMMIT_ROLLS:
            # AsidState's second word; the lock follows the state.
            cell = int(gdb.parse_and_eval("(unsigned long)&asid_cell")) + 8
            inferior = gdb.selected_inferior()
            # The commit runs in the kernel, which every root maps at its own address.
            word = inferior.read_memory(cell, 8)  # gdb-memory-read: kernel data, CPU stopped at EL1
            generation = int.from_bytes(word.tobytes(), "little")
            inferior.write_memory(cell, (generation + 1).to_bytes(8, "little"))
            self.rolls[where] += 1
            print(f"generation {generation} -> {generation + 1} at {where}'s commit",
                  flush=True)
        return False


class FalseReport(Exception):
    """Core 0 reported a core 1 that started and ticks as one that did not."""


class FailStop(Exception):
    """The kernel stopped after a commit that met a new generation."""


def refuse_false_report() -> None:
    with output_lock:
        text = bytes(output).replace(b"\r", b"")
    _, found, rest = text.partition(CORE1)
    if b"\n" in rest and CORE1_OK not in text:
        raise FalseReport((found + rest.split(b"\n")[0]).decode())


def run_to(breakpoint_, reached, what: str) -> None:
    while True:
        with output_lock:
            written = len(output)
        # gdb-stage-span: the first stage spans the boot before the secondaries start, so each renews while the guest writes UART (#1855)
        outcome, _ = continue_by_ticks(reached, (CORE0_THREAD,), STEP_TICKS)
        refuse_false_report()
        with output_lock:
            advanced = len(output) > written
        if outcome == DONE or not advanced or capture_timeout.expired(time.monotonic()):
            break
    breakpoint_.delete()
    if outcome == QUIET:
        raise RuntimeError(f"core 0 did not reach {what}")
    if outcome != DONE:
        raise RuntimeError("inconclusive: the guest stalled before core 0 "
                           f"reached {what}")


def hold_core0_in_waits() -> None:
    for name, word, waiter, after, nth in WAITS:
        if after is not None:
            entered = CallFrom(after, waiter)
            run_to(entered, lambda: entered.left == 0, f"{after} in {waiter}")
        call = CallFrom(word, waiter, nth)
        run_to(call, lambda: call.left <= 0, f"the {name} wait")
        back = ReturnTo(call.returns_to)
        run_to(back, lambda: back.reached, f"the {name} wait's read")
        # scheduler-locking-waiver: core 0 stands just after a plain read in a wait that holds no lock, and cores 2 and 3 are not started yet
        gdb.execute("set scheduler-locking on")
        gdb.execute(f"thread {CORE1_THREAD}")
        # gdb-stage-span: starts with core 0 stopped inside the wait; core 1 only has to take ticks
        outcome, ticks = continue_by_ticks(lambda: False, (CORE1_THREAD,),
                                           HOLD_TICKS, slice_seconds=2.0)
        gdb.execute(f"thread {CORE0_THREAD}")
        gdb.execute("set scheduler-locking off")
        if outcome != QUIET:
            raise RuntimeError(f"inconclusive: core 1 took {ticks} of {HOLD_TICKS} ticks "
                               f"while core 0 was held in the {name} wait")
        print(f"held core 0 in the {name} wait for {ticks} ticks of core 1")


def roll_over_in_commits() -> None:
    """Run to the shell while commits meet new generations."""
    breakpoints = [RolledOverCommit(commit) for commit in COMMITS]

    def booted() -> bool:
        with output_lock:
            return BOOT_DONE in bytes(output).replace(b"\r", b"")

    while True:
        with output_lock:
            written = len(output)
        # gdb-stage-span: spans the boot's fixtures and init, so each renews while the guest writes UART (#1855)
        outcome, _ = continue_by_ticks(booted, (CORE0_THREAD,), STEP_TICKS)
        with output_lock:
            text, advanced = bytes(output), len(output) > written
        if FAILED in text:
            raise FailStop
        if outcome == DONE:
            break
        if not advanced or capture_timeout.expired(time.monotonic()):
            raise RuntimeError("the boot stalled while commits met new generations")
    for breakpoint_ in breakpoints:
        breakpoint_.delete()
    missing = [name for name, rolls in RolledOverCommit.rolls.items() if rolls == 0]
    if missing:
        raise RuntimeError(f"no commit from {', '.join(missing)}")


def main() -> None:
    global capture_timeout
    started = time.monotonic()
    capture_timeout = ProgressTimeout(BOOT_TIMEOUT, BATCH_CEILING, started)
    timing = AwaitTiming(
        f"{UART_LOG}.await-rollover.jsonl", started, BATCH_CEILING, (), (),
        label=LABEL, origin=f"GDB batch start (UART inactivity {BOOT_TIMEOUT:g}s)",
        milestones=("bring-up holds", "rolled-over commits", "exec retry", "clone retry", "shell after retries"))
    try:
        run(timing)
    finally:
        timing.finish(time.monotonic())


def run(timing) -> None:
    # The UART is `wait=on`: QEMU starts when it is connected, and its gdb
    # stub answers from then on. Attaching stops the machine within
    # milliseconds, long before the boot's first stable activation, which
    # comes after its early fixtures.
    threading.Thread(target=reader, args=(connect(capture_timeout.deadline),),
                     daemon=True).start()
    gdb.execute(f"target remote :{os.environ['AFFINITY_GDB_GDB_PORT']}")
    gdb.execute(f"set *(unsigned long *)&kernel_process_rollover_busy_injections = {BUSY_STOPS}")
    gdb.execute(f"set *(unsigned long *)&kernel_process_clone_rollover_busy_injections = {BUSY_STOPS}")
    hold_core0_in_waits()
    timing.record("bring-up holds", True, time.monotonic())
    roll_over_in_commits()
    timing.record("rolled-over commits", True, time.monotonic())
    gdb.execute("detach")
    while not capture_timeout.expired(time.monotonic()):
        with output_lock:
            text = bytes(output).replace(b"\r", b"")
        for name, marker in (("exec retry", RETRIED), ("clone retry", CLONE_RETRIED)):
            if marker in text:
                timing.record(name, True, time.monotonic())
        refuse_false_report()
        if FAILED in text:
            verdict(False, "an activation that met a Busy world stop or a rollover "
                           "fail-stopped the kernel instead of retrying")
            return
        if (CORE1_OK in text and RETRIED in text and CLONE_RETRIED in text and
                BOOT_DONE in text.split(RETRIED, 1)[1] and
                BOOT_DONE in text.split(CLONE_RETRIED, 1)[1]):
            timing.record("shell after retries", True, time.monotonic())
            verdict(True, f"an exec and a fork child activation each met "
                          f"{BUSY_STOPS} Busy world stops, retried, rolled "
                          "the ASID counter over, and the boot finished; "
                          f"so did {sum(map(len, COMMITS.values()))} callers whose "
                          "commit met a rollover finished after its prepare; "
                          f"core 0 held for {HOLD_TICKS} ticks in each of "
                          f"{len(WAITS)} bring-up waits still reported core 1")
            return
        time.sleep(0.1)
    if RETRIED not in bytes(output):
        verdict(False, "no exec activation reported the injected Busy world stops")
    elif CLONE_RETRIED not in bytes(output):
        verdict(False, "no fork child activation reported the injected Busy world stops")
    else:
        verdict(False, "the boot did not reach the shell after the retry")


try:
    main()
except FalseReport as report:
    verdict(False, "core 0 lost a second inside a bring-up wait and reported "
                   f"a core 1 that started and ticks as `{report}`")
except FailStop:
    verdict(False, "a commit that met a rollover finished after its prepare "
                   f"fail-stopped the kernel: {RolledOverCommit.rolls}")
except Exception as error:  # pylint: disable=broad-except
    verdict(False, f"check error: {error}")
