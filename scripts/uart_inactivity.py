"""A UART wait bounded by guest silence, under a ceiling (GitHub issue #1958).

A whole boot measured against a fixed wall-clock mark fails a guest that is
still writing when the host is loaded (#1956: the oops child_exec guest wrote
its last byte 0.25 s before a fixed 90 s deadline, running about 8x slower
than alone). This is the shape run_kernel_ddb_driver.py and
run_kernel_uart_driver.py already use, shared by the drivers #1958 swept:

- `budget` is the inactivity limit: the wait fails once the guest has written
  nothing for that long. The first deadline is `started + budget`, so a guest
  that never writes fails exactly when a fixed deadline would have.
- Every arrival moves the deadline to `arrival + budget`, never past
  `started + ceiling_factor * budget`, the last resort against a guest that
  talks forever without reaching its marker.
- `silence_note()` says when the guest last wrote, so a failure reads as slow
  (still talking at the ceiling) or stopped (silent for the budget).

Only the wait changes; every verdict stays the driver's own.
"""

CEILING_FACTOR = 3


class InactivityDeadline:
    def __init__(self, started, budget, ceiling_factor=CEILING_FACTOR):
        if budget <= 0:
            raise ValueError("inactivity budget must be positive")
        self.started = started
        self.ceiling_factor = ceiling_factor
        self.budget = budget
        self.ceiling = started + ceiling_factor * budget
        self.deadline = started + budget
        self.last_output = None

    def output(self, now):
        """Record guest output at `now` and renew the budget, under the ceiling."""
        self.last_output = now
        self.deadline = max(self.deadline, min(now + self.budget, self.ceiling))

    def expired(self, now):
        return now >= self.deadline

    def remaining(self, now):
        return max(0.0, self.deadline - now)

    def silence_note(self, now):
        return silence_note(self.last_output, self.started, now)


def silence_note(last_output, started, ended):
    """`; ...` text naming when the guest last wrote, for a failure line."""
    if last_output is None:
        return "; the guest wrote nothing on the UART"
    return (f"; last UART output at {last_output - started:.1f}s, "
            f"then silent for {ended - last_output:.1f}s to the end at "
            f"{ended - started:.1f}s")
