"""A UART inactivity limit that asks the guest before it calls it stalled.

GitHub issue #2004: a driver that types a command and waits for its answer
gave the guest a number of host seconds of UART silence. Silence alone cannot
tell a guest that stopped from one the host hardly ran. So when the limit
comes, GuestProgressTimeout asks how many timer ticks each core took in the
silence. The kernel re-arms its timer from each tick's handler, so a tick the
host was too late for is not made up: the count is the time the guest had.

The silence is refused when the first of these holds:

- every core had the limit's worth of ticks: the guest had its time and said
  nothing. An idle guest, one that lost its input included, reaches this
  about two seconds after a 45 s limit: each tick is re-armed a little late,
  and 60 to 63 a second were read from an idle QEMU guest;
- some core took no tick for the whole limit: it is stopped, or masked, and
  waiting longer cannot tell which;
- the ticks cannot be read: the limit alone decides, as it always did;
- the silence reached CEILING_FACTOR limits (scripts/uart_inactivity.py), or
  the caller's own ceiling passed.
"""

import re
import subprocess

from capture_kernel_console import qmp
from progress_timeout import ProgressTimeout
from uart_inactivity import CEILING_FACTOR

# timer_tick_period() in kernel/arch/arm64/kernel/timer.tkb is
# counter_frequency() >> 6; check_secondary_tick_count_layout.py holds both.
TICKS_PER_SECOND = 64
# The first look comes after this much silence, the next ones as often, and
# each second once the limit has passed.
SAMPLE_SECONDS = 5.0


def tick_reader(socket_path, elf, cores):
    """A function that returns each core's tick count, or None.

    Reads secondary_tick_count through the QMP monitor's physical-memory
    `xp`, which does not stop the guest; the kernel is identity-mapped."""
    address = None

    def read():
        nonlocal address
        try:
            if address is None:
                listing = subprocess.run(["llvm-nm-20", str(elf)], check=True,
                                         capture_output=True, text=True).stdout
                address = int(re.search(r"^([0-9a-f]+) \w secondary_tick_count$",
                                        listing, re.M)[1], 16)
            reply = qmp(socket_path, "human-monitor-command",
                        {"command-line": f"xp /{cores}gx {address:#x}"})
            words = [int(word, 16) for line in reply.splitlines()
                     for word in line.partition(":")[2].split()]
        except (OSError, RuntimeError, ValueError, TypeError,
                subprocess.SubprocessError):
            return None
        return words if len(words) == cores else None
    return read


class GuestProgressTimeout(ProgressTimeout):
    def __init__(self, timeout, ceiling, started, read_ticks):
        super().__init__(timeout, ceiling, started)
        self.read_ticks = read_ticks
        self.longest_silence = 0.0
        self.reason = ""
        self._forget()

    def _forget(self):
        self.first = None    # (time, counts) of the first look in this silence
        self.last = None
        self.moved_at = {}   # core -> when its count was last seen to move
        self.next_look = self.last_progress + SAMPLE_SECONDS

    def observe(self, now):
        self.longest_silence = max(self.longest_silence, now - self.last_progress)
        super().observe(now)
        self._forget()

    def _look(self, now):
        counts = self.read_ticks()
        self.next_look = (min(now + SAMPLE_SECONDS, self.deadline)
                          if now < self.deadline else now + 1.0)
        if counts is None:
            return False
        if self.first is None:
            self.first = (now, counts)
            # A core whose count is 0 was never started.
            self.moved_at = {core: now for core, count in enumerate(counts) if count}
        else:
            for core in self.moved_at:
                if counts[core] != self.last[core]:
                    self.moved_at[core] = now
        self.last = counts
        return True

    def expired(self, now):
        silence = now - self.last_progress
        looked = None
        if now >= self.next_look:
            looked = self._look(now)
        if now < self.deadline:
            return False
        if now >= self.ceiling:
            self.reason = "the whole wait reached its ceiling"
            return True
        if silence >= CEILING_FACTOR * self.timeout:
            self.reason = (f"silent for {CEILING_FACTOR} times the "
                           f"{self.timeout:g}s limit")
            return True
        if looked is None and self.first is not None:
            return False     # The next look decides.
        if not looked or not self.moved_at:
            self.reason = "its ticks could not be read" if not looked else "no core ticks"
            return True
        first_at, first = self.first
        # The first look came late: what passed before it counts as given.
        given = first_at - self.last_progress
        stopped = [core for core, at in self.moved_at.items()
                   if now - at >= self.timeout - given]
        if stopped:
            self.reason = "no tick on core " + ", ".join(map(str, stopped))
            return True
        least = min(self.last[core] - first[core] for core in self.moved_at)
        had = given + least / TICKS_PER_SECOND
        if had >= self.timeout:
            self.reason = f"every core had {had:.0f}s of ticks in the silence"
            return True
        return False
