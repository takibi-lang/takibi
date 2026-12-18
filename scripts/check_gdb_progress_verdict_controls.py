#!/usr/bin/env python3
"""GitHub issue #878: the gdb_progress users keep STALLED inconclusive.

scripts/gdb_progress.py continue_by_ticks() ends a stage DONE, QUIET (every
listed vCPU took its ticks and the condition never held: a finding) or
STALLED (the guest was not given the time: inconclusive). Only QUIET may
become a negative verdict. console-hold's controls live in
check_ddb_rpi5_capture_controls.py; these drive the other three users --
affinity-gdb's run(), peer-exit's top level and exec-enomem's reach() --
against a fake gdb whose guest stops taking ticks (STALLED) or keeps taking
them without reaching the breakpoint (QUIET), at each stage in turn, and
require the inconclusive wording exactly for STALLED.

The fake stub also keeps QEMU's PhyMemMode, and every tick read must find
the caller's mode restored after it (#878).
"""

import contextlib
import io
import os
from pathlib import Path
import runpy
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
CASES = CaseCount()
INCONCLUSIVE = "inconclusive"
HARDWARE_BREAKPOINT = 2


class Guest:
    """A fake gdb module over a guest whose breakpoints are hit in creation
    order: the first `reachable` stages are reached within one tick; at the
    next, each `continue` takes `after` ticks (0: STALLED, many: QUIET)."""

    def __init__(self, reachable: int, after: int, physical: int = 0,
                 reservation_stops: bool = False, late: int = 0,
                 uart: Path | None = None):
        self.reachable = reachable
        # #1855: the first stage is reached only after `late` continues of
        # `after` ticks each; each of those writes a UART line when `uart`
        # names a log (a slow boot that is still advancing).
        self.late = late
        self.uart = uart
        self.after = after
        self.ticks = 0
        self.physical = physical
        self.reservation_stops = reservation_stops
        self.created = []
        self.reservations = []
        guest = self

        class Breakpoint:
            def __init__(self, spec, type=None, wp_class=None, internal=False,
                         temporary=False):
                self.hit_count = 0
                self.reached = False
                self.condition = None
                self.thread = None
                self.stage = len(guest.created)
                if type == HARDWARE_BREAKPOINT and temporary:
                    guest.reservations.append(self)
                else:
                    guest.created.append(self)

            def delete(self):
                pass

        self.module = SimpleNamespace(
            Breakpoint=Breakpoint, BP_WATCHPOINT=1, WP_WRITE=1,
            BP_HARDWARE_BREAKPOINT=HARDWARE_BREAKPOINT,
            GdbError=RuntimeError, error=RuntimeError,
            execute=self.execute, parse_and_eval=self.parse_and_eval,
            selected_inferior=lambda: SimpleNamespace(
                threads=lambda: [SimpleNamespace(num=n) for n in (1, 2)]),
            selected_thread=lambda: SimpleNamespace(num=1, global_num=1))

    def execute(self, command, to_string=False):
        if command == "maintenance packet qqemu.PhyMemMode":
            return f'sending: "qqemu.PhyMemMode"\nreceived: "{self.physical}"\n'
        if command.startswith("maintenance packet Qqemu.PhyMemMode:"):
            self.physical = int(command[-1])
            return "received: \"OK\"\n"
        if command == "continue":
            stage = self.created[-1]
            if self.reservation_stops and stage.stage == 0:
                for reservation in self.reservations:
                    if not reservation.reached:
                        reservation.observed = (0, 1, 2, 2)
                        reservation.reached = True
                        # A GDB stop at a planned reservation can precede
                        # the next tick on every CPU.
                        return ""
            if stage.stage == 0 and self.late > 0:
                self.late -= 1
                self.ticks += self.after
                if self.uart is not None:
                    with self.uart.open("ab") as log:
                        log.write(b"boot line\n")
                return ""
            if stage.stage < self.reachable:
                stage.hit_count += 1
                stage.reached = True
                # The reservation observations precede the armed watchpoint.
                # Real claim values are checked in the DDB integration lane.
                for reservation in self.reservations:
                    reservation.observed = (0, 1, 2, 2)
                self.ticks += 1
            else:
                self.ticks += self.after
        if command.startswith("info symbol"):
            return "somewhere in section .text"
        return ""

    def parse_and_eval(self, expression):
        if "secondary_tick_count" in expression:
            if self.physical != 1:
                raise RuntimeError("tick read outside PhyMemMode")
            return self.ticks
        return 0


def fresh(guest):
    for module in ("gdb_progress", "gdb_tick_count"):
        sys.modules.pop(module, None)
    return patch.dict(sys.modules, {"gdb": guest.module})


def prefix(path: Path, footer: str) -> str:
    source = path.read_text()
    return source[:source.rindex(footer)]


def affinity_case(reachable: int, after: int, expected: str):
    CASES.note()
    path = ROOT / "scripts/kernel_affinity_gdb_check.py"
    guest = Guest(reachable, after)
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        env = {"AFFINITY_GDB_SERIAL_PORT": "1", "AFFINITY_GDB_GDB_PORT": "2",
               "AFFINITY_GDB_UART_LOG": str(root / "uart"),
               "AFFINITY_GDB_VERDICT": str(root / "verdict"),
               "AFFINITY_GDB_INIT_LISTENER": str(root / "init"),
               "AFFINITY_GDB_NETWORK_READY": str(root / "net")}
        namespace = {"__file__": str(path), "__name__": "affinity_progress_control"}
        with patch.dict(os.environ, env, clear=True), fresh(guest), \
                contextlib.redirect_stdout(io.StringIO()):
            exec(compile(prefix(path, "\ntry:\n    run()"), str(path), "exec"),
                 namespace)
            namespace["connect"] = lambda *_: SimpleNamespace(sendall=lambda _: None)
            namespace["threading"] = SimpleNamespace(
                Thread=lambda **_: SimpleNamespace(start=lambda: None))
            namespace["seen"] = lambda *_, **__: True
            namespace["run"]()
            text = (root / "verdict").read_text()
    check("affinity-gdb", reachable, after, text, expected, guest)


def peer_exit_case(reachable: int, after: int, expected: str,
                   reservation_stops: bool = False, late: int = 0,
                   writes: bool | None = None):
    CASES.note()
    directory = tempfile.TemporaryDirectory()
    uart = Path(directory.name) / "uart.log"
    uart.write_bytes(b"")
    guest = Guest(reachable, after, reservation_stops=reservation_stops,
                  late=late, uart=uart if writes else None)
    env = {"KERNEL_PEER_EXIT_TIMEOUT": "180"}
    if writes is not None:
        env["KERNEL_PEER_EXIT_UART_LOG"] = str(uart)
    with directory, patch.dict(os.environ, env), fresh(guest):
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                runpy.run_path(str(ROOT / "scripts/kernel_peer_exit_check.py"))
            text = "PASS"
        except RuntimeError as error:
            text = str(error) + "\n"
    if late and writes and len(guest.created) < 2:
        raise SystemExit("FAIL gdb_progress verdict control peer-exit: a first "
                         "stage that kept writing UART did not renew its "
                         f"window (#1855): {text!r}")
    check("peer-exit", reachable, after, text, expected, guest)


def exec_enomem_case(after: int, expected: str):
    CASES.note()
    path = ROOT / "scripts/kernel_exec_enomem_check.py"
    guest = Guest(0, after, physical=1)
    with tempfile.TemporaryDirectory() as directory:
        env = {"AFFINITY_GDB_UART_LOG": str(Path(directory) / "uart"),
               "AFFINITY_GDB_VERDICT": str(Path(directory) / "verdict")}
        namespace = {"__file__": str(path), "__name__": "enomem_progress_control"}
        with patch.dict(os.environ, env, clear=True), fresh(guest):
            exec(compile(prefix(path, "\ntry:\n    run()"), str(path), "exec"),
                 namespace)
            try:
                namespace["reach"](guest.module.Breakpoint("x"), "cpu-0-marker")
                text = "reached"
            except RuntimeError as error:
                text = str(error)
    check("exec-enomem", 0, after, text, expected, guest, physical=1)


def check(name, reachable, after, text, expected, guest, physical=0):
    stalled = after == 0
    if expected not in text or (INCONCLUSIVE in text) != stalled:
        raise SystemExit(f"FAIL gdb_progress verdict control {name} stage "
                         f"{reachable} ({'STALLED' if stalled else 'QUIET'}): "
                         f"expected {expected!r}, got {text!r}")
    if guest.physical != physical:
        raise SystemExit(f"FAIL gdb_progress verdict control {name}: the tick "
                         f"reads left PhyMemMode {guest.physical}, the caller "
                         f"had {physical}")


def main():
    for after in (0, 1000):
        stalled = after == 0
        for stage, quiet in ((0, "never asked"), (1, "handler did not run"),
                             (2, "never dispatched getcpu again")):
            affinity_case(stage, after, INCONCLUSIVE + " at the " +
                          ("ask", "handler", "return")[stage] if stalled else quiet)
        for stage in (0, 1):
            peer_exit_case(stage, after, INCONCLUSIVE if stalled
                           else "was not reached within")
        exec_enomem_case(after, INCONCLUSIVE if stalled else
                         "was not reached within")
    peer_exit_case(1, 1000, "was not reached within", reservation_stops=True)
    peer_exit_case(0, 0, INCONCLUSIVE, reservation_stops=True)
    # GitHub issue #1855: a first stage that outlasts one tick window while
    # the guest keeps writing UART renews and reaches the peer exit; the same
    # slow boot with no UART log is the old QUIET red; a guest silent for a
    # whole window is still a finding.
    # The renewed stage is reached; the reply stage (no renewal) is then the
    # one left QUIET, so its message carries no UART wording.
    peer_exit_case(1, 1000, "ticks on every vCPU\n", late=6, writes=True)
    peer_exit_case(1, 1000, "was not reached within", late=6)
    peer_exit_case(1, 1000, "with no guest UART output\n", late=6, writes=False)
    report_pass("gdb_progress verdict controls",
                "affinity-gdb (ask, handler, return), peer-exit (armed, reply) and "
                "exec-enomem read a stalled guest as inconclusive and a quiet "
                "one as a finding, and every tick read restores the caller's "
                "PhyMemMode (#878); peer-exit's armed stage renews its window "
                "only while the guest writes UART (#1855)", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
