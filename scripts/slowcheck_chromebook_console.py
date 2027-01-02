#!/usr/bin/env python3
"""chromebook_console.py and chromebook_boot_stick.py against pseudoterminals
standing in for SuzyQ (#2678).

A temporary sysfs tree describes a USB device 18d1:5014 whose interfaces are
numbered against the ttyUSB order, plus a serial adapter of another maker, and
the device nodes are links to pseudoterminals. No real device is opened and
the lease registry is temporary. Slow lane: it runs the tool as processes and
waits on deadlines.
"""

import fcntl
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tempfile
import termios
import time
from unittest.mock import patch

import chromebook_console
from pass_line import CaseCount, report_pass

# The planted lease wait is not the run's own, and a land's variables must not
# change what a planted holder does (#1145).
for _name in ("TAKIBI_LAND_ALLCHECK", "TAKIBI_LANE_TIMING_DIR",
              "TAKIBI_AWAIT_TIMING_LANE", "TAKIBI_RESOURCE_LEASE_HELD",
              "TAKIBI_LAND_WAIT_TIMEOUT"):
    os.environ.pop(_name, None)

TOOL = Path(__file__).resolve().parent / "chromebook_console.py"
BOOT = TOOL.with_name("chromebook_boot_stick.py")
# Esc, Down Enter to the boot manager, Up Enter to its last entry.
BOOT_KEYS = [line.encode() for column_row in
             ("1 1", "11 6", "11 4", "11 7", "11 4")
             for line in (f"kbpress {column_row} 1", f"kbpress {column_row} 0")]
# The bound of a wait that is meant to succeed; a passing case ends long before.
LONG = 60


class Stand:
    """The fake device: sysfs, device nodes and one pseudoterminal each."""

    def __init__(self, root):
        self.root = Path(root)
        self.sysfs = self.root / "sys"
        self.dev = self.root / "dev"
        self.dev.mkdir(parents=True)
        (self.sysfs / "class" / "tty").mkdir(parents=True)
        self.master = {}
        # ttyUSB0 is another maker's adapter; the consoles follow in reverse.
        self.add("ttyUSB0", "0403:6001", 0, "decoy")
        self.add("ttyUSB1", "18d1:5014", 2, "ec")
        self.add("ttyUSB2", "18d1:5014", 1, "ap")
        self.add("ttyUSB3", "18d1:5014", 0, "gsc")

    def add(self, tty, usb, interface, name, bus="1-1"):
        master, slave = os.openpty()
        # Raw before anything is written to the master, so that nothing is
        # echoed or held for a newline; the settings stay while the master is
        # open.
        attributes = termios.tcgetattr(slave)
        attributes[0] = attributes[1] = attributes[3] = 0
        termios.tcsetattr(slave, termios.TCSANOW, attributes)
        node = os.ttyname(slave)
        number = os.fstat(slave).st_rdev
        os.close(slave)
        self.master[name] = master
        vendor, product = usb.split(":")
        device = self.sysfs / "devices" / f"{bus}-{usb.replace(':', '-')}"
        port = device / f"{bus}:1.{interface}" / tty
        port.mkdir(parents=True)
        (device / "idVendor").write_text(vendor + "\n")
        (device / "idProduct").write_text(product + "\n")
        (port.parent / "bInterfaceNumber").write_text(f"{interface:02x}\n")
        entry = self.sysfs / "class" / "tty" / tty
        entry.mkdir()
        (entry / "device").symlink_to(port)
        (entry / "dev").write_text(f"{os.major(number)}:{os.minor(number)}\n")
        (self.dev / tty).symlink_to(node)

    def argv(self, *arguments):
        return [sys.executable, str(TOOL), "--sysfs-root", str(self.sysfs),
                "--dev-root", str(self.dev), *arguments]

    def env(self, **extra):
        return dict(os.environ, TAKIBI_SESSION_REGISTRY=str(self.root),
                    TAKIBI_SESSION="control", **extra)

    def tool(self, *arguments, **extra):
        return subprocess.run(self.argv(*arguments), env=self.env(**extra),
                              capture_output=True, text=True, timeout=LONG)

    def start(self, *arguments):
        return subprocess.Popen(self.argv(*arguments), env=self.env(),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True)

    def write(self, name, data):
        os.write(self.master[name], data)

    def received(self, name, wait=0.0):
        """What the tool wrote to one console."""
        data = b""
        while select.select([self.master[name]], [], [], wait)[0]:
            try:
                chunk = os.read(self.master[name], 4096)
            except OSError:  # no slave is open
                break
            data += chunk
            wait = 0.0
        return data

    def command(self, name, process):
        """Wait until one whole command line arrives on `name`."""
        data = b""
        # fixed-deadline: a local process writes one short line
        for _ in range(LONG * 20):
            data += self.received(name, 0.05)
            if data.endswith(b"\r"):
                return data
            if process.poll() is not None:
                break
            select.select([], [], [], 0.01)
        raise AssertionError(f"no command on {name}: {data!r} "
                             f"{process.communicate()}")


def boot_stick(stand, report, port80, timeout):
    """Run the boot script against a stand-in EC: (process, error, written)."""
    process = subprocess.Popen(
        [sys.executable, str(BOOT), "--sysfs-root", str(stand.sysfs),
         "--dev-root", str(stand.dev), "--timeout", str(timeout)],
        env=stand.env(), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        text=True)
    pending, written = b"", []
    end = time.monotonic() + LONG
    # fixed-deadline: local processes exchange a dozen short lines
    while process.poll() is None and time.monotonic() < end:
        pending += stand.received("ec", 0.05)
        time.sleep(0.02)
        while b"\r" in pending:
            line, pending = pending.split(b"\r", 1)
            written.append(line)
            if line == b"apreset":
                stand.write("ec", b"[1.0 KB enable]\r\n")
            elif written.count(b"kbpress 11 4 0") == 2 and report:
                # A str: the stick program's line, not one the kernel emits.
                stand.write("ap",
                            "takibi stick: report 0x00000001\r\n".encode())
                report = False
            elif line == b"port80":
                stand.write("ec", port80)
    _, error = process.communicate(timeout=LONG)
    return process, error, written


def lines(text):
    """Console lines without their times, which must be present."""
    result = []
    for line in text.splitlines():
        match = re.fullmatch(
            r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z (.*)", line)
        assert match, line
        result.append(match.group(1))
    return result


def main():
    cases = CaseCount()

    cases.note()  # the drain goes on while the chip delivers older output
    reads = [(False, 4096), (False, 512), (False, 0)]
    with patch.object(chromebook_console, "pump",
                      lambda *args, **kwargs: reads.pop(0)):
        chromebook_console.drain([], None, "ec")
    assert not reads, reads

    with tempfile.TemporaryDirectory() as temporary:
        stand = Stand(temporary)

        cases.note()  # the consoles are told apart by interface, not number
        listed = stand.tool("list")
        assert listed.returncode == 0, listed.stderr
        assert listed.stdout.split() == [
            "gsc", str(stand.dev / "ttyUSB3"), "ap", str(stand.dev / "ttyUSB2"),
            "ec", str(stand.dev / "ttyUSB1")], listed.stdout

        cases.note()  # capture: times, names, escapes, a log, partial lines
        stand.write("gsc", b"State Opened\r\n> ")
        stand.write("ap", b"\x1bboot\r\n")
        stand.write("ec", b"port\t80\r\n")
        log = Path(temporary) / "capture.log"
        result = stand.tool("capture", "--seconds", "1", "--log", str(log))
        assert result.returncode == 0, result.stderr
        assert sorted(lines(result.stdout)) == [
            "ap| \\x1bboot", "ec| port\t80", "gsc| > ",
            "gsc| State Opened"], result.stdout
        assert log.read_text() == result.stdout

        cases.note()  # a command gets an answer; the other consoles are kept
        stand.write("ec", b"stale Build\r\n")
        process = stand.start("send", "ec", "version", "--expect",
                              "Build .*", "--timeout", str(LONG))
        assert stand.command("ec", process) == b"version\r"
        stand.write("ap", b"from the cpu\r\n")
        stand.write("ec", b"Build   magolor\r\n> ")
        out, err = process.communicate(timeout=LONG)
        assert process.returncode == 0, err
        seen = lines(out)
        assert seen[0] == "ec| stale Build", out
        assert seen[1] == "ec sent| version", out
        assert "ap| from the cpu" in seen and "ec| Build   magolor" in seen, out

        cases.note()  # a pattern on another console than the one written
        process = stand.start("send", "ec", "apreset", "--power", "--on", "ap",
                              "--expect", "reset done", "--timeout", str(LONG))
        assert stand.command("ec", process) == b"apreset\r"
        stand.write("ec", b"reset done\r\n")
        stand.write("ap", b"reset done")
        out, err = process.communicate(timeout=LONG)
        assert process.returncode == 0, err
        assert "ap| reset done" in lines(out), out

        cases.note()  # `$` waits for the line to be complete
        process = stand.start("send", "ap", "count", "--expect",
                              r"^count=.*$", "--timeout", str(LONG))
        assert stand.command("ap", process) == b"count\r"
        stand.write("ap", b"count=1")
        select.select([], [], [], 0.3)
        stand.write("ap", b"2\r\n")
        out, err = process.communicate(timeout=LONG)
        assert process.returncode == 0, err
        assert "ap| count=12" in lines(out), out

        cases.note()  # output from before the command does not match
        stand.write("gsc", b"State Opened\r\n")
        result = stand.tool("send", "gsc", "ccd", "--expect", "Opened",
                            "--timeout", "0.5")
        assert result.returncode == 1, result.stdout
        assert "no 'Opened' on gsc within 0.5s; 0 bytes" in result.stderr, \
            result.stderr
        assert stand.received("gsc") == b"ccd\r"

        cases.note()  # a command outside the lists is never written
        for console, command, extra in (
                ("gsc", "ccd reset factory", ("--power",)),
                ("gsc", "wp disable", ("--power",)),
                ("gsc", "version\rwp disable", ()),
                ("ec", "cutoff", ("--power",)),
                ("ec", "flashwp disable", ("--power",)),
                ("ec", "", ()),
                ("ap", "a\nb", ()),
                ("ec", "apreset", ()),
                ("gsc", "ecrst pulse", ())):
            result = stand.tool("send", console, command, "--expect", "x",
                                *extra)
            assert result.returncode == 2, (command, result)
            assert "FAIL chromebook-console:" in result.stderr, result.stderr
            assert result.stdout == "", result.stdout
            assert stand.received(console) == b"", command

        cases.note()  # a port that another process holds is refused
        held = os.open(stand.dev / "ttyUSB2", os.O_RDONLY | os.O_NOCTTY)
        try:
            result = stand.tool("capture", "--seconds", "1")
        finally:
            os.close(held)
        assert result.returncode == 2, result
        assert f"already open by pid {os.getpid()}" in result.stderr, \
            result.stderr

        cases.note()  # the lease: one user of the machine at a time
        (stand.root / "leases").mkdir(exist_ok=True)
        with open(stand.root / "leases" / "chromebook.lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = stand.tool("capture", "--seconds", "1",
                                TAKIBI_RESOURCE_LEASE_TIMEOUT="1")
        assert result.returncode == 1, result
        assert "chromebook was still held" in result.stderr, result.stderr

        cases.note()  # a console that goes away ends the run
        process = stand.start("capture", "ec", "--seconds", str(LONG))
        assert process.stderr.readline() == "listening on ec\n"
        os.close(stand.master.pop("ec"))
        out, err = process.communicate(timeout=LONG)
        assert process.returncode == 1, (out, err)
        assert "the ec console was lost" in err, err

    good = b"  7f c1 c2 c3\r\n  c4 d0 fe c5 c6 <--new\r\n> "
    for report, port80, status, message, sent in (
            (True, good, 0, "the stick program runs",
             [b"apreset", *BOOT_KEYS, b"port80"]),
            # A report from before the reset does not count.
            (False, good, 1, "no first report", [b"apreset", *BOOT_KEYS]),
            (True, b"  71 7f <--new\r\n> ", 1, "does not end with c1..c6",
             [b"apreset", *BOOT_KEYS, b"port80"])):
        with tempfile.TemporaryDirectory() as temporary:
            cases.note()
            stand = Stand(temporary)
            stand.write("ap",
                        "takibi stick: report 0x00000001\r\n".encode())
            process, error, written = boot_stick(
                stand, report, port80, LONG if report else 1)
            assert process.returncode == status, (process.returncode, error)
            assert message in error, error
            assert written == sent, written

    with tempfile.TemporaryDirectory() as temporary:
        stand = Stand(temporary)
        cases.note()  # a missing console is named
        (stand.sysfs / "class" / "tty" / "ttyUSB2" / "dev").write_text("0:0\n")
        result = stand.tool("list")
        assert result.returncode == 2, result
        assert "no device node for the ap console" in result.stderr, \
            result.stderr
        os.unlink(stand.sysfs / "class" / "tty" / "ttyUSB2" / "device")
        result = stand.tool("send", "gsc", "version", "--expect", "x")
        assert result.returncode == 2, result
        assert "no ap console: no ttyUSB of USB device 18d1:5014 interface 1" \
            in result.stderr, result.stderr

        cases.note()  # two such devices are not guessed between
        stand.add("ttyUSB4", "18d1:5014", 0, "second", bus="1-2")
        result = stand.tool("list")
        assert result.returncode == 2, result
        assert "more than one USB device" in result.stderr, result.stderr

    report_pass("chromebook-console controls",
                "consoles found by USB identity; capture, send and expect, "
                "refusals and the lease, and the boot key sequence, on "
                "pseudoterminals", cases=cases.ran)


if __name__ == "__main__":
    main()
