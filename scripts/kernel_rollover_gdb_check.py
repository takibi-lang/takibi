"""GitHub issues #1738, #1737, #2026, #632: ASID rollovers while other cores run.

Runs inside gdb-multiarch (`gdb -batch -x`), started by
scripts/run_kernel_affinity_gdb_qemutest.sh with
KERNEL_QEMU_AFFINITY_GDB_MODE=rollover, which launches QEMU and the network
peer and passes the ports and paths in the environment.

A real boot assigns a few hundred address-space numbers and never rolls over.
So gdb makes it happen: in up to ROLLS commits of each caller that installs a
process's address space, it voids every number (the generation moves on) and
exhausts the counter, which is what the 65,535th assignment of a generation
finds. This is judged, through the boot and then a program with threads that is
started from the shell:

- #1738: at every install, the number is not the one that another core has in
  TTBR0_EL1 for another address space. A rollover restarts the numbers at 2
  while the other cores keep running under theirs; the kernel that did not
  keep those numbers back gave them out again within a few commits.
- #2373: threads of one process run on several cores with one address space,
  and a TLBI names it by one number. So the number is also the one that every
  other core has in TTBR0_EL1 for the same address space. Rollovers are added
  for this while a core runs an address space that several cores have run. The
  boot itself never has two threads on two cores: its fixtures run on core 0.
- #1737, #632, #2026: no caller stops the kernel. An exit has no later try, so
  its rollover happens while the world stop is held, as by another core: the
  kernel that needed the stop for a rollover stopped for good there.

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
from struct_layout_gdb import read_structs  # noqa: E402


SERIAL_PORT = int(os.environ["AFFINITY_GDB_SERIAL_PORT"])
UART_LOG = os.environ["AFFINITY_GDB_UART_LOG"]
VERDICT = os.environ["AFFINITY_GDB_VERDICT"]
INIT_LISTENER = os.environ["AFFINITY_GDB_INIT_LISTENER"]
NETWORK_READY = os.environ["AFFINITY_GDB_NETWORK_READY"]
BOOT_TIMEOUT = float(os.environ.get("AFFINITY_GDB_BOOT_TIMEOUT", "120"))
BATCH_CEILING = float(os.environ.get("GDB_BATCH_TIMEOUT", "600")) - 10.0

LABEL = "kernel/qemu affinity-rollover"
# Beside the kernel.elf that this debugs.
STRUCTS = Path(__file__).resolve().parent.parent / "kernel/build/qemu/main.o.facts/structs.tsv"
# The boot reached the persistent shell.
BOOT_DONE = b"interactive shell: uart blocked\n"
# Six threads of one process that wake each other through pipes, and what the
# program says when they are done.
THREADS = b"/bin/hackbench -T -p -g 1 -f 3 -l 20\n"
THREADS_DONE = b"\nTime: "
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

# Who commits an activation, and through which function. Each one rolls over up
# to ROLLS times and at least once: the first ones come from the boot's
# fixtures, and the scheduler's and the blocking switch are rare once the
# machine is idle.
ROLLS = 8
# Commits that roll over because threads run, and how many installs beside a
# running thread of the same process, under a void number, the lane needs.
THREAD_ROLLS = 12
THREAD_INSTALLS = 1
EXIT = "kernel_process_exit_reserved"
TTBR_TABLE = 0x0000_FFFF_FFFF_FFFE
COMMITS = {
    "process_image_commit_current_activation": (
        "kernel_process_activate_stable_root",
        "kernel_process_activate_current_root"),
    "process_image_commit_activation": (
        "kernel_process_secondary_start_reserved",
        "kernel_process_schedule_reserved",
        "kernel_process_block_reserved",
        EXIT),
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


def kernel_word(expression: str) -> int:
    """The address of a kernel word, which every root maps at its own address."""
    return int(gdb.parse_and_eval(f"(unsigned long)&{expression}"))


def read_word(address: int) -> int:
    word = gdb.selected_inferior().read_memory(address, 8)  # gdb-memory-read: kernel data, CPU stopped at EL1
    return int.from_bytes(word.tobytes(), "little")


def write_word(address: int, value: int) -> None:
    gdb.selected_inferior().write_memory(address, value.to_bytes(8, "little"))


def asid_word(field: str) -> int:
    """The address of a field of AsidState, by the compiler's own layout."""
    rows = dict(read_structs(STRUCTS).get("AsidState", ()))
    return kernel_word("asid_cell") + int(rows[field])


def need_rollover() -> None:
    """Do a rollover's bookkeeping and exhaust the counter once more.

    Nothing was handed out in the generation that starts here, so the missing
    flush is made up for by the rollover that the next assignment finds.
    """
    # `kept` follows `running` and has the same type.
    size = asid_word("kept") - asid_word("running")
    running = gdb.selected_inferior().read_memory(asid_word("running"), size)  # gdb-memory-read: kernel data, CPU stopped at EL1
    gdb.selected_inferior().write_memory(asid_word("kept"), running.tobytes())
    write_word(asid_word("next"), read_word(kernel_word("asid_last")) + 1)
    generation = asid_word("generation")
    write_word(generation, read_word(generation) + 1)


def roots_elsewhere() -> list[tuple[int, int, int]]:
    """(core, root, number) of every other core's TTBR0_EL1."""
    here = gdb.selected_thread()
    found = []
    try:
        for thread in gdb.selected_inferior().threads():
            if thread.num != here.num:
                thread.switch()
                ttbr = int(gdb.parse_and_eval("(unsigned long)$TTBR0_EL1"))
                found.append((thread.num - 1, ttbr & TTBR_TABLE, ttbr >> 48))
    finally:
        here.switch()
    return found


class RollingCommit(gdb.Breakpoint):
    """Makes the first commits of each caller need a rollover."""

    rolls: dict[str, int] = {name: 0 for callers in COMMITS.values()
                             for name in callers}

    def __init__(self, commit: str):
        super().__init__(commit, internal=True)

    def stop(self) -> bool:
        where = gdb.execute(f"info symbol {int(gdb.parse_and_eval('$x30')):#x}",
                            to_string=True).split(" ")[0]
        if where == EXIT:
            ExitUnderStop.release()
        if self.rolls.get(where, ROLLS) < ROLLS:
            need_rollover()
            self.rolls[where] += 1
        elif Install.thread_rolls < THREAD_ROLLS:
            running = {root for _, root, _ in roots_elsewhere()} & Install.threaded
            if running:
                need_rollover()
                Install.thread_rolls += 1
                Install.void = running
        return False


class ExitUnderStop(gdb.Breakpoint):
    """Holds the world stop from an exit's start to its commit."""

    held = 0
    exits = 0

    def __init__(self):
        super().__init__(EXIT, internal=True)

    @classmethod
    def release(cls) -> None:
        if cls.held:
            write_word(cls.held, 0)
            cls.held = 0

    def stop(self) -> bool:
        claimed = kernel_word("kernel_world_stop")
        if self.exits < ROLLS and not self.held and read_word(claimed) == 0:
            write_word(claimed, 1)
            type(self).held = claimed
            type(self).exits += 1
            need_rollover()
        return False


class InvariantStop(gdb.Breakpoint):
    """The kernel gave up. Its report would wait for the held world stop."""

    chain: str | None = None

    def stop(self) -> bool:
        type(self).chain = gdb.execute("bt 6", to_string=True)
        return True


class Install(gdb.Breakpoint):
    """Compares each installed number with the ones the other cores run under."""

    installs = 0
    shared: str | None = None
    # Roots that two cores ran at once, those that ran at the last rollover
    # made for them, and the installs of one of the latter.
    threaded: set[int] = set()
    void: set[int] = set()
    thread_rolls = 0
    thread_installs = 0

    def __init__(self):
        super().__init__("mmu_activate_root", internal=True)

    def stop(self) -> bool:
        kind = type(self)
        kind.installs += 1
        here = gdb.selected_thread().num - 1
        root, number = (int(gdb.parse_and_eval(f"(unsigned long)${name}"))
                        for name in ("x0", "x1"))
        beside = False
        for core, other, other_number in roots_elsewhere():
            if other_number == number and other != root:
                kind.shared = (f"core {here} installs root {root:#x} under number "
                               f"{number} while core {core} runs root {other:#x} under it")
                return True
            if other == root and number > 1:
                if other_number != number:
                    kind.shared = (f"core {here} installs root {root:#x} under number "
                                   f"{number} while core {core} runs it under {other_number}")
                    return True
                kind.threaded.add(root)
                beside = True
        if beside and root in kind.void:
            kind.thread_installs += 1
        kind.void.discard(root)
        return False


class FalseReport(Exception):
    """Core 0 reported a core 1 that started and ticks as one that did not."""


class FailStop(Exception):
    """The kernel stopped at an activation that needed a rollover."""


class SharedNumber(Exception):
    """Two cores have one number for two spaces, or two for one."""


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


def roll_over_in_commits(connection) -> None:
    """Run to the shell, and then a program with threads, while commits roll over."""
    breakpoints = [RollingCommit(commit) for commit in COMMITS]
    breakpoints += [ExitUnderStop(), Install(),
                    InvariantStop("kernel_invariant_stop_asm", internal=True),
                    InvariantStop("kernel_invariant_stop_with_frame_asm", internal=True)]

    run_until(BOOT_DONE)
    run_threads(connection)
    for breakpoint_ in breakpoints:
        breakpoint_.delete()
    ExitUnderStop.release()
    missing = [name for name, rolls in RollingCommit.rolls.items() if rolls == 0]
    if missing:
        raise RuntimeError(f"no commit from {', '.join(missing)}")


def run_threads(connection) -> None:
    connection.sendall(THREADS)
    run_until(THREADS_DONE)
    if Install.thread_installs < THREAD_INSTALLS:
        raise RuntimeError(
            "no thread was installed after a rollover beside another one of its "
            f"process: {Install.thread_rolls} rollovers, "
            f"{len(Install.threaded)} threaded roots")


def run_until(line: bytes) -> None:
    def reached() -> bool:
        with output_lock:
            return (Install.shared is not None or InvariantStop.chain is not None or
                    line in bytes(output).replace(b"\r", b""))

    while True:
        with output_lock:
            written = len(output)
        # gdb-stage-span: spans the boot's fixtures and init, so each renews while the guest writes UART (#1855)
        outcome, _ = continue_by_ticks(reached, (CORE0_THREAD,), STEP_TICKS)
        with output_lock:
            text, advanced = bytes(output), len(output) > written
        if Install.shared is not None:
            raise SharedNumber(Install.shared)
        if InvariantStop.chain is not None or FAILED in text:
            raise FailStop
        if outcome == DONE:
            break
        if not advanced or capture_timeout.expired(time.monotonic()):
            gdb.execute("thread apply all bt 8")
            raise RuntimeError(
                "the boot stalled while commits rolled over: "
                f"{RollingCommit.rolls}, exits under a held stop: "
                f"{ExitUnderStop.exits}, held now: {bool(ExitUnderStop.held)}, "
                f"next number {read_word(asid_word('next'))}, "
                f"generation {read_word(asid_word('generation'))}")


def main() -> None:
    global capture_timeout
    started = time.monotonic()
    capture_timeout = ProgressTimeout(BOOT_TIMEOUT, BATCH_CEILING, started)
    timing = AwaitTiming(
        f"{UART_LOG}.await-rollover.jsonl", started, BATCH_CEILING, (), (),
        label=LABEL, origin=f"GDB batch start (UART inactivity {BOOT_TIMEOUT:g}s)",
        milestones=("bring-up holds", "rolled-over commits"))
    try:
        run(timing)
    finally:
        timing.finish(time.monotonic())


def run(timing) -> None:
    # The UART is `wait=on`: QEMU starts when it is connected, and its gdb
    # stub answers from then on. Attaching stops the machine within
    # milliseconds, long before the boot's first stable activation, which
    # comes after its early fixtures.
    connection = connect(capture_timeout.deadline)
    threading.Thread(target=reader, args=(connection,), daemon=True).start()
    gdb.execute(f"target remote :{os.environ['AFFINITY_GDB_GDB_PORT']}")
    hold_core0_in_waits()
    timing.record("bring-up holds", True, time.monotonic())
    roll_over_in_commits(connection)
    timing.record("rolled-over commits", True, time.monotonic())
    gdb.execute("detach")
    refuse_false_report()
    with output_lock:
        reported = CORE1_OK in bytes(output).replace(b"\r", b"")
    if not reported:
        raise RuntimeError("core 0 did not report core 1")
    verdict(True, f"{sum(RollingCommit.rolls.values())} rollovers in "
                  f"{len(RollingCommit.rolls)} callers, "
                  f"{ExitUnderStop.exits} of them in an exit while the world stop "
                  f"was held; in {Install.installs} installs no number was in use "
                  "on another core for another address space, and "
                  f"{Install.thread_installs} thread(s) installed after a rollover beside "
                  "another of the same process took its number; the boot finished; "
                  f"core 0 held for {HOLD_TICKS} ticks in each of "
                  f"{len(WAITS)} bring-up waits still reported core 1")


try:
    main()
except FalseReport as report:
    verdict(False, "core 0 lost a second inside a bring-up wait and reported "
                   f"a core 1 that started and ticks as `{report}`")
except SharedNumber as shared:
    verdict(False, f"after a rollover {shared}")
except FailStop:
    print(InvariantStop.chain, flush=True)
    verdict(False, "an activation that needed an ASID rollover "
                   f"stopped the kernel: {RollingCommit.rolls}, "
                   f"exits under a held stop: {ExitUnderStop.exits}")
except Exception as error:  # pylint: disable=broad-except
    verdict(False, f"check error: {error}")
