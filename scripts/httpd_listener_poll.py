"""Bounded ps polling until only the BusyBox httpd listener remains.

GitHub issue #1920: BusyBox httpd -f forks one worker per connection. The
client has the whole response before that worker drains its socket, exits
and is reaped, so the first ps after a response may still list it (seen
once on the RPi5 board: PIDs 2 and 4, PID 4 gone by the DDB walk seconds
later). Poll until exactly the listener remains; a worker that never goes
away (a zombie or a stuck exit) still fails after PS_POLLS snapshots, and a
missing listener fails at once.

GitHub issue #1926: the QEMU and RPi5 shell smokes share this verdict, so
neither relies on its ps happening to run long after the last response.
"""

PS_POLLS = 5
PS_POLL_SECONDS = 1


class ListenerPoll:
    """Judge successive httpd process counts from fresh ps snapshots."""

    def __init__(self, polls=PS_POLLS):
        self.polls = polls
        self.taken = 0

    def record(self, count):
        """Return True for exactly one listener, False to take another
        snapshot after PS_POLL_SECONDS; raise RuntimeError on a verdict."""
        self.taken += 1
        if count == 1:
            return True
        if count != 0 and self.taken < self.polls:
            return False
        raise RuntimeError(f"ps showed {count} HTTPd processes; expected one listener "
                           f"(after {self.taken} of {self.polls} snapshots)")
