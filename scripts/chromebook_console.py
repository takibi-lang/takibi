#!/usr/bin/env python3
"""The Chromebook's three serial consoles over SuzyQ (GitHub issue #2678).

  chromebook_console.py list
  chromebook_console.py capture [gsc|ap|ec ...] [--seconds N] [--log FILE]
  chromebook_console.py send {gsc,ap,ec} COMMAND --expect REGEX
                             [--on {gsc,ap,ec}] [--timeout S] [--log FILE]
                             [--power]

The security chip (gsc), CPU (ap) and embedded controller (ec) consoles are
interfaces 0, 1 and 2 of USB device 18d1:5014. They are found by that
identity in sysfs, never by ttyUSB number.

`capture` only reads. `send` reads all three consoles, writes one command line
to one of them and waits until REGEX appears on that console (or on --on),
counting only what arrives after the command. In REGEX, `^` and `$` are the
start and end of a line, and `$` matches only once the line is complete. Each
received line is printed,
and appended to --log, with a UTC time and the console's name. The time is when
the host read the line: the security chip keeps output that nobody read, so the
first lines of a run can be older. A log can hold device identifiers: keep it
outside the checkout and do not publish it.

One process uses the consoles at a time: both commands take the `chromebook`
lease (scripts/resource_lease.sh) and refuse a port that another visible
process holds open. Processes of other users or outside this container are
not visible.

On the gsc and ec consoles only the commands listed below are sent. The read
only ones need no flag. The reset and power ones need --power, against a
mistyped command: the machine is the agents' to reset and power (maintainer,
2027-01-02). Nothing here changes CCD or write protect, or writes flash; a
person types such a command by hand. This bounds this tool, not a shell that
can open the ports. The ap console takes any single line.

Exit status: 0 done or matched, 1 no match, lost console or held lease,
2 refused (usage, missing or busy device, command not listed).
"""

import argparse
import datetime
import fcntl
import os
import re
import select
import signal
import stat
import sys
import termios
import time

USB_ID = ("18d1", "5014")
CONSOLES = ("gsc", "ap", "ec")  # the index is bInterfaceNumber
LEASE = "chromebook"

# Whole-line regular expressions.
READ_ONLY = {
    "gsc": ("help", "version", "ccd", "ccdstate", "wp", "sysinfo", "gettime"),
    "ec": ("help", "version", "sysinfo", "gettime", "powerinfo", "battery",
           "lidstate", "port80", "temps", "taskinfo"),
}
POWER = {
    "gsc": ("ecrst pulse", "sysrst pulse"),
    "ec": ("apreset", "apshutdown", "powerbtn( [0-9]{1,5})?", "lidopen",
           "kbpress [0-9]{1,2} [0-9]{1,2} [01]"),
}
# Before a command is sent, the awaited console is read until it has been
# quiet this long, so that output from before cannot satisfy --expect. A
# console that never falls quiet is read for the limit.
DRAIN_SECONDS = 0.3
DRAIN_LIMIT_SECONDS = 3.0
PARTIAL_LINE_SECONDS = 1.0
LINE_LIMIT = 4096


class Refusal(Exception):
    """Nothing was sent; exit 2."""


class Lost(Exception):
    """A console went away while in use; exit 1."""


def command_refusal(console, command, power):
    """Why `command` may not be written to `console`, or None."""
    if not all(" " <= char <= "~" for char in command):
        return "a command is one line of printable ASCII"
    if console == "ap":
        return None
    if any(re.fullmatch(pattern, command) for pattern in READ_ONLY[console]):
        return None
    if any(re.fullmatch(pattern, command) for pattern in POWER[console]):
        if power:
            return None
        return (f"'{command}' resets, powers or types on the machine; it needs "
                "--power")
    return (f"'{command}' is not a listed {console} command; this tool does "
            "not send it")


def _read_attribute(path):
    try:
        with open(path, encoding="ascii") as stream:
            return stream.read().strip()
    except OSError:
        return ""


def find_consoles(sysfs, dev_roots, wanted):
    """{name: device node} for `wanted`, by USB identity."""
    found = {}
    tty_class = os.path.join(sysfs, "class", "tty")
    for entry in sorted(os.listdir(tty_class)):
        if not entry.startswith("ttyUSB"):
            continue
        interface = os.path.dirname(
            os.path.realpath(os.path.join(tty_class, entry, "device")))
        device = os.path.dirname(interface)
        if (_read_attribute(os.path.join(device, "idVendor")),
                _read_attribute(os.path.join(device, "idProduct"))) != USB_ID:
            continue
        number = _read_attribute(os.path.join(interface, "bInterfaceNumber"))
        if number not in ("00", "01", "02"):
            continue
        name = CONSOLES[int(number)]
        if name in found:
            raise Refusal("more than one USB device 18d1:5014 is connected")
        found[name] = (entry, _read_attribute(
            os.path.join(tty_class, entry, "dev")))
    nodes = {}
    for name in wanted:
        if name not in found:
            raise Refusal(
                f"no {name} console: no ttyUSB of USB device 18d1:5014 "
                f"interface {CONSOLES.index(name)}; is the SuzyQ cable "
                "connected to the Chromebook and this host?")
        entry, number = found[name]
        for root in dev_roots:
            path = os.path.join(root, entry)
            try:
                status = os.stat(path)
            except OSError:
                continue
            if stat.S_ISCHR(status.st_mode) and number == (
                    f"{os.major(status.st_rdev)}:{os.minor(status.st_rdev)}"):
                nodes[name] = path
                break
        else:
            raise Refusal(f"no device node for the {name} console: no {entry} "
                          f"with number {number} under {', '.join(dev_roots)}")
    return nodes


def holders(path):
    """Other visible processes that hold the device of `path` open."""
    device = os.stat(path).st_rdev
    pids = []
    for pid in os.listdir("/proc"):
        if not pid.isdigit() or int(pid) == os.getpid():
            continue
        try:
            descriptors = os.listdir(f"/proc/{pid}/fd")
        except OSError:
            continue
        for descriptor in descriptors:
            try:
                status = os.stat(f"/proc/{pid}/fd/{descriptor}")
            except OSError:
                continue
            if stat.S_ISCHR(status.st_mode) and status.st_rdev == device:
                pids.append(pid)
                break
    return pids


def _stamp():
    now = datetime.datetime.now(datetime.timezone.utc)
    return now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"


def _printable(data):
    return "".join(chr(byte) if 32 <= byte < 127 or byte == 9
                   else f"\\x{byte:02x}" for byte in data)


class Console:
    def __init__(self, name, path, write):
        self.name = name
        self.pending = bytearray()
        self.stamp = ""
        self.last = 0.0
        busy = holders(path)
        if busy:
            raise Refusal(f"the {name} console {path} is already open by "
                          f"pid {', '.join(busy)}; one reader at a time")
        access = os.O_RDWR if write else os.O_RDONLY
        try:
            self.fd = os.open(path, access | os.O_NOCTTY | os.O_NONBLOCK)
        except OSError as error:
            raise Refusal(f"cannot open the {name} console {path}: "
                          f"{error.strerror}") from error
        fcntl.ioctl(self.fd, termios.TIOCEXCL)
        # Raw 8N1 at 115200, and no hang-up on close.
        attributes = termios.tcgetattr(self.fd)
        attributes[0] = attributes[1] = attributes[3] = 0
        attributes[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
        attributes[4] = attributes[5] = termios.B115200
        attributes[6][termios.VMIN] = 1
        attributes[6][termios.VTIME] = 0
        termios.tcsetattr(self.fd, termios.TCSANOW, attributes)

    def read(self, emit):
        try:
            data = os.read(self.fd, 4096)
        except BlockingIOError:
            return b""
        except OSError as error:
            raise Lost(f"the {self.name} console was lost: "
                       f"{error.strerror}") from error
        if not data:
            raise Lost(f"the {self.name} console was lost: end of file")
        if not self.pending:
            self.stamp = _stamp()
        self.pending += data
        self.last = time.monotonic()
        while b"\n" in self.pending:
            line, _, rest = self.pending.partition(b"\n")
            emit(self.stamp, self.name, bytes(line).rstrip(b"\r"))
            self.pending = bytearray(rest)
            self.stamp = _stamp()
        if len(self.pending) > LINE_LIMIT:
            self.flush(emit)
        return data

    def flush(self, emit):
        if self.pending:
            emit(self.stamp, self.name, bytes(self.pending).rstrip(b"\r"))
            self.pending = bytearray()

    def close(self):
        try:
            # A pseudoterminal keeps the exclusive flag past this close.
            fcntl.ioctl(self.fd, termios.TIOCNXCL)
        except OSError:
            pass
        os.close(self.fd)


def found(expect, received):
    """Whether `expect` is in what arrived, `$` meaning a complete line.

    The byte appended keeps `$` from matching where the input stops for now,
    and a match that takes that byte in (`.*$`) does not count.
    """
    text = bytes(received).replace(b"\r", b"")
    match = expect.search(text + b"\0")
    return match is not None and match.end() <= len(text)


def pump(consoles, emit, seconds, expect=None, on=None):
    """Read for `seconds` (None: until interrupted) or until `expect` is on
    the console `on`. Returns (matched, bytes received from `on`)."""
    deadline = None if seconds is None else time.monotonic() + seconds
    received = bytearray()
    total = 0
    # fixed-deadline: the caller's bound on a console session, not a boot
    while deadline is None or time.monotonic() < deadline:
        wait = 0.2
        if deadline is not None:
            wait = max(0.0, min(wait, deadline - time.monotonic()))
        ready = select.select([c.fd for c in consoles], [], [], wait)[0]
        # fixed-deadline: the clock here only ends a partial line, no wait
        for console in consoles:
            if console.fd in ready:
                data = console.read(emit)
                if console.name == on:
                    total += len(data)
                    if expect is not None:
                        received += data
                        if found(expect, received):
                            return True, total
                        del received[:-65536]
            elif time.monotonic() - console.last > PARTIAL_LINE_SECONDS:
                console.flush(emit)
    return False, total


def drain(consoles, emit, on):
    end = time.monotonic() + DRAIN_LIMIT_SECONDS
    # fixed-deadline: a bound for a console that never falls quiet
    while time.monotonic() < end:
        if not pump(consoles, emit, DRAIN_SECONDS, on=on)[1]:
            return


def send_line(console, command):
    data = command.encode("ascii") + b"\r"
    while data:
        if not select.select([], [console.fd], [], 5)[1]:
            raise Lost(f"the {console.name} console does not take input")
        data = data[os.write(console.fd, data):]


def run(args):
    expect = None
    if args.action == "send":
        try:
            expect = re.compile(args.expect.encode("utf-8"), re.MULTILINE)
        except re.error as error:
            raise Refusal(f"bad --expect: {error}") from error
    names = (getattr(args, "consoles", None) or list(CONSOLES))
    names = [name for name in CONSOLES if name in names]
    nodes = find_consoles(args.sysfs_root, args.dev_root or ["/dev-host", "/dev"],
                          names)
    if args.action == "list":
        for name in names:
            print(f"{name:4}{nodes[name]}")
        return 0

    log = open(args.log, "a", encoding="ascii") if args.log else None

    def emit(stamp, name, line):
        text = f"{stamp} {name}| {_printable(line)}"
        print(text, flush=True)
        if log:
            print(text, file=log, flush=True)

    consoles = []
    try:
        for name in names:
            write = args.action == "send" and name == args.console
            consoles.append(Console(name, nodes[name], write))
        print(f"listening on {' '.join(names)}", file=sys.stderr, flush=True)
        if args.action == "capture":
            pump(consoles, emit, args.seconds)
            return 0
        on = args.on or args.console
        drain(consoles, emit, on)
        target = consoles[names.index(args.console)]
        emit(_stamp(), f"{args.console} sent", args.command.encode("ascii"))
        send_line(target, args.command)
        matched, total = pump(consoles, emit, args.timeout, expect, on)
        if matched:
            return 0
        print(f"FAIL chromebook-console: no {args.expect!r} on {on} within "
              f"{args.timeout:g}s; {total} bytes received there",
              file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 0 if args.action == "capture" else 1
    finally:
        for console in consoles:
            console.flush(emit)
            console.close()
        if log:
            log.close()


def under_lease():
    lock = os.path.realpath("/proc/self/fd/7")
    return (os.environ.get("TAKIBI_RESOURCE_LEASE_HELD") == LEASE
            and lock.endswith(f"/leases/{LEASE}.lock"))


def take_lease(script, argv):
    """Run `script` again under the chromebook lease, unless it holds it."""
    if under_lease():
        return
    here = os.path.dirname(os.path.realpath(__file__))
    os.execvp("bash", [
        "bash", "-c",
        '. "$1" && resource_lease_acquire chromebook "$(basename "$2")" '
        '&& exec python3 "$2" "${@:3}"',
        "bash", os.path.join(here, "resource_lease.sh"),
        os.path.realpath(script), *argv])


def parse(argv):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    # For the controls, which stand pseudoterminals in for the device.
    parser.add_argument("--sysfs-root", default="/sys", help=argparse.SUPPRESS)
    parser.add_argument("--dev-root", action="append", help=argparse.SUPPRESS)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("list")
    capture = actions.add_parser("capture")
    capture.add_argument("consoles", nargs="*", metavar="gsc|ap|ec")
    capture.add_argument("--seconds", type=float)
    capture.add_argument("--log")
    send = actions.add_parser("send")
    send.add_argument("console", choices=CONSOLES)
    send.add_argument("command")
    send.add_argument("--expect", required=True)
    send.add_argument("--on", choices=CONSOLES)
    send.add_argument("--timeout", type=float, default=5.0)
    send.add_argument("--log")
    send.add_argument("--power", action="store_true")
    args = parser.parse_args(argv)
    if args.action == "capture":
        unknown = [name for name in args.consoles if name not in CONSOLES]
        if unknown:
            parser.error(f"unknown console {unknown[0]}")
    return args


def main(argv):
    args = parse(argv)
    try:
        if args.action == "send":
            refusal = command_refusal(args.console, args.command, args.power)
            if refusal:
                raise Refusal(refusal)
        if args.action != "list":
            take_lease(__file__, argv)
        signal.signal(signal.SIGTERM, signal.default_int_handler)
        return run(args)
    except Refusal as error:
        print(f"FAIL chromebook-console: {error}", file=sys.stderr)
        return 2
    except Lost as error:
        print(f"FAIL chromebook-console: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
