#!/usr/bin/env python3
"""Boot the Chromebook from its USB stick with nobody at it (GitHub issue #2678).

  chromebook_boot_stick.py [--log FILE] [--timeout S]

Resets the CPU (EC `apreset`) and drives the firmware's setup screen blind
with EC `kbpress`, because the screen is not visible from the host. The keys,
on MrChromebox 2612.1 as installed:

  Esc          during the boot splash opens the front page (`Continue`, three
               manager forms, `Reset`)
  Down, Enter  opens the first form, the Boot Manager
  Up, Enter    boots its last entry, which is the stick

The splash waits only a few seconds, so Esc is timed from the EC's line `KB
enable`, printed when the firmware sets the keyboard up. The key positions in
the EC matrix (column, row) are those of the scan code table in the EC source,
common/keyboard_8042_sharedlib.c. Another firmware, or another boot entry
added after the stick's, changes the sequence.

Success is the stick program's first report on the CPU console and its port
0x80 codes c1..c6 on the EC console. The program then keeps running. All
three consoles are logged as chromebook_console.py logs them, and the
`chromebook` lease is held throughout.

Exit status: 0 booted, 1 not booted or a console lost, 2 refused (missing or
busy device).
"""

import argparse
import os
import re
import signal
import sys
import time

import chromebook_console as console_tool

# EC matrix positions, column then row.
KEYS = {"Esc": (1, 1), "Down": (11, 6), "Up": (11, 7), "Enter": (11, 4)}
# After `KB enable`, then between the key that opens a screen and the next
# key, while the firmware draws it. Measured on the machine.
SPLASH_DELAY = 0.5
SCREEN_DELAY = 1.5
KEY_HOLD = 0.1
KEY_GAP = 0.25
MENU = ("Esc", None, "Down", "Enter", None, "Up", "Enter")
REPORT = re.compile(rb"stick: report 0x00000001\b")
PORT80 = re.compile(rb"c1\s+c2\s+c3\s+c4\s[0-9a-f\s]*c5\s+c6\s+<--new")


class Machine:
    def __init__(self, nodes, log):
        self.log = log
        self.booted = False
        self.ec_lines = []
        self.consoles = []
        try:
            for name in console_tool.CONSOLES:
                self.consoles.append(
                    console_tool.Console(name, nodes[name], name == "ec"))
        except Exception:
            self.close()
            raise
        self.ec = self.consoles[console_tool.CONSOLES.index("ec")]

    def emit(self, stamp, name, line):
        if name == "ap" and REPORT.search(line):
            self.booted = True
        if name == "ec":
            self.ec_lines.append(line)
        text = f"{stamp} {name}| {console_tool._printable(line)}"
        print(text, flush=True)
        if self.log:
            print(text, file=self.log, flush=True)

    def send(self, command):
        refusal = console_tool.command_refusal("ec", command, True)
        assert refusal is None, refusal
        self.emit(console_tool._stamp(), "ec sent", command.encode("ascii"))
        console_tool.send_line(self.ec, command)

    def read(self, seconds):
        console_tool.pump(self.consoles, self.emit, seconds)

    def press(self, key):
        column, row = KEYS[key]
        try:
            self.send(f"kbpress {column} {row} 1")
            self.read(KEY_HOLD)
        finally:
            # A key left down repeats until someone releases it.
            self.send(f"kbpress {column} {row} 0")
        self.read(KEY_GAP)

    def close(self):
        for console in self.consoles:
            console.flush(self.emit)
            console.close()


def boot(machine, timeout):
    """None when the stick booted, else what did not happen."""
    console_tool.drain(machine.consoles, machine.emit, "ec")
    # Reports of a program that was already running do not count.
    machine.booted = False
    machine.send("apreset")
    if not console_tool.pump(machine.consoles, machine.emit, 20,
                             re.compile(rb"KB enable"), "ec")[0]:
        return "no `KB enable` from the EC after apreset"
    machine.read(SPLASH_DELAY)
    for key in MENU:
        if key is None:
            machine.read(SCREEN_DELAY)
        else:
            machine.press(key)
    deadline = time.monotonic() + timeout
    # fixed-deadline: a bound on one boot of the stick after the last key
    while not machine.booted and time.monotonic() < deadline:
        machine.read(0.2)
    if not machine.booted:
        return (f"no first report of the stick program on the CPU console "
                f"within {timeout:g}s")
    machine.read(1.0)
    del machine.ec_lines[:]
    machine.send("port80")
    console_tool.pump(machine.consoles, machine.emit, 8,
                      re.compile(rb"<--new"), "ec")
    if not PORT80.search(b"\n".join(machine.ec_lines)):
        return "the port 0x80 history does not end with c1..c6"
    return None


def main(argv):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--log")
    parser.add_argument("--timeout", type=float, default=30.0)
    # For the controls, which stand pseudoterminals in for the device.
    parser.add_argument("--sysfs-root", default="/sys", help=argparse.SUPPRESS)
    parser.add_argument("--dev-root", action="append", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    try:
        console_tool.take_lease(__file__, argv)
        signal.signal(signal.SIGTERM, signal.default_int_handler)
        nodes = console_tool.find_consoles(
            args.sysfs_root, args.dev_root or ["/dev-host", "/dev"],
            console_tool.CONSOLES)
        log = open(args.log, "a", encoding="ascii") if args.log else None
        machine = Machine(nodes, log)
        try:
            failure = boot(machine, args.timeout)
        finally:
            machine.close()
    except console_tool.Refusal as error:
        print(f"FAIL chromebook-boot-stick: {error}", file=sys.stderr)
        return 2
    except console_tool.Lost as error:
        print(f"FAIL chromebook-boot-stick: {error}", file=sys.stderr)
        return 1
    if failure:
        print(f"FAIL chromebook-boot-stick: {failure}", file=sys.stderr)
        return 1
    print("OK chromebook-boot-stick: the stick program runs", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
