#!/usr/bin/env python3
"""Controls of the CPython canary's reading and of its image (GitHub issue #2367).

kernelcheck-dma-qemu shows that a good run passes, and nothing else shows that a
bad one fails. Without a guest this plants: a QEMU log whose
syscalls interleave, block and fault; commands that fail in each way; a console
on which a command ends; a page that nobody asked the host's server for; a
package that does not have its sha256; a .pyc that does not match its source;
and a small tree, whose image must come out the same twice.
"""

from argparse import Namespace
import contextlib
import http.client
import io
from pathlib import Path
import re
import struct
import sys
import tempfile
from unittest.mock import patch

import cpython_canary_image as image
from pass_line import report_pass
import qemu_syscall_log as reader
import run_cpython_canary as canary

PROBE = reader.Probe(0x40001000, 0x40002004)
TABLE = {25: ("fcntl", ["fd", "cmd", "arg"]), 63: ("read", ["fd", "buf", "count"]),
         221: ("execve", ["filename", "argv", "envp"]), 222: ("mmap", ["addr", "len"])}
CHECKED = []


def expect(name, got, want):
    if got != want:
        sys.exit(f"FAIL cpython-canary-controls: {name}: got {got!r}, expected {want!r}")
    CHECKED.append(name)


def dump(pc, sp, registers):
    """One register dump in the layout of QEMU 8.2 for AArch64."""
    cells = [f"X{index:02d}={registers.get(index, 0):016x}" for index in range(31)]
    text = f" PC={pc:016x} " + " ".join(cells[:3]) + "\n"
    for start in range(3, 31, 4):
        text += " ".join(cells[start:start + 4]) + ("\n" if start + 4 < 31 else "")
    return text + f" SP={sp:016x}\nPSTATE=60000005 -ZC- EL1h\n"


def entry(frame, number, *arguments):
    return dump(PROBE.entry, frame - 64, {1: number, 7: frame, **dict(enumerate(arguments, 2))})


def answer(frame, action, value, link=PROBE.answer):
    return dump(PROBE.answer, frame, {0: action, 1: value & (2 ** 64 - 1), 30: link})


def check_syscall_log(directory):
    one, two = 0x201000, 0x202000
    text = (entry(one, 221, 0x10) +               # execve: does not come back
            entry(two, 63, 0, 0x7000, 1) +
            entry(one, 222, 0, 0x574000, 5) +
            answer(two, reader.BLOCK, 0) +
            answer(one, reader.RESUME, -reader.EINVAL) +
            entry(two, 63, 0, 0x7000, 1) +        # woken: the same call again
            answer(two, reader.RESUME, 1) +
            entry(one, 25, 3, 4, 0x800) + answer(one, reader.RESUME, -reader.ENOSYS) +
            entry(one, 25, 3, 4, 0x800) + answer(one, reader.RESUME, -reader.ENOSYS) +
            entry(one, 63, 9, 0x7000, 1) +
            answer(one, 4, 0, link=0x40002100))   # a fault ended the process
    path = directory / "qemu.log"
    log = reader.SyscallLog(path, PROBE)
    expect("a log that is not there yet", log.poll(), 0)
    # The log grows while it is read, so it is cut in the middle of a line.
    half = len(text) // 2 + 7
    path.write_text(text[:half], encoding="ascii")
    log.poll()
    with open(path, "a", encoding="ascii") as handle:
        handle.write(text[half:])
    expect("calls", log.poll(), 6)
    expect("answers", [call.answer() for call in log.calls],
           ["no return", "0x1", "-EINVAL", "-ENOSYS", "-ENOSYS", "no return"])
    expect("a woken call is one call", log.calls[1].retries, 1)
    expect("EINVAL list", reader.answers(log.calls, reader.EINVAL, TABLE),
           ["nr=222 mmap(addr=0x0, len=0x574000)"])
    expect("ENOSYS list", reader.answers(log.calls, reader.ENOSYS, TABLE),
           ["nr=25 fcntl(fd=0x3, cmd=0x4, arg=0x800) x2"])
    expect("the program's calls", len(canary.program_calls(log.calls)), 5)
    return log


def check_verdicts(log):
    good = canary.Command("print", ["python3", "-c", "print(42)"], "42")
    expect("typed line", good.line, "python3 -c 'print(42)'")
    expect("pass", good.problem(0, "x\n42\n"), None)
    expect("wrong output", "no output line" in good.problem(0, "421\n"), True)
    expect("status", good.problem(127, "42\n"), "exit status 127")
    expect("signal", good.problem(139, "42\n"), "exit status 139 (signal 11)")

    def last_lines(outcomes, unimplemented, problem=None, host=None):
        lines, passed = canary.report([good], outcomes, unimplemented, problem, log,
                                      host or {}, TABLE)
        return lines, passed
    lines, passed = last_lines({"print": canary.Outcome("PASS", "exit status 0")}, [(278, 5)])
    expect("a pass still lists what is missing",
           (passed, "missing syscalls: 278 unknown" in lines,
            "syscalls with a missing part: 25 fcntl" in lines), (True, True, True))
    for verdict in ("FAIL", "HUNG", "SLOW", "STOPPED"):
        lines, passed = last_lines({"print": canary.Outcome(verdict, "why")}, None)
        expect(f"{verdict} fails", (passed, lines[-1]),
               (False, f"FAIL cpython canary: print {verdict} (why)"))
        expect(f"{verdict} without DDB still lists",
               "missing or partial syscalls: 25 fcntl" in lines, True)
    lines, passed = last_lines({}, None, "the shell never became ready; last lines: x")
    expect("a boot failure", (passed, lines[-1]),
           (False, "FAIL cpython canary: the shell never became ready; print not reached"))
    for verdict, blame in (("PASS", "not in the image"), ("FAIL", "in the IMAGE")):
        lines, _ = last_lines({"print": canary.Outcome("FAIL", "why")}, [], None,
                              {"print": canary.Outcome(verdict, "why")})
        expect(f"host reference {verdict}", any(blame in line for line in lines), True)
    left_out = "left out under user mode: thread_probe thread_count\n"
    for failed, there, blame in (
            (["thread_count"], [], "which cannot judge thread_count"),
            (["terminal", "thread_count"], [],
             "so the fault is not in the image, and it cannot judge thread_count"),
            (["terminal"], ["database"], "so the fault is not in the image"),
            (["terminal"], ["terminal"], "so the fault is in the IMAGE")):
        guest, reference = (canary.Outcome("FAIL" if names else "PASS", "why", output="".join(
            f"{name}: FAILED AssertionError: \n" for name in names)) for names in (failed, there))
        reference.output = left_out + reference.output
        expect(f"{failed} here and {there} there", canary.blame(guest, reference), blame)

    lines, passed = canary.report([good], {"print": canary.Outcome("FAIL", "why")}, None, None,
                                  log, {}, TABLE, gate=True)
    expect("a gate fails without a syscall list",
           (passed, any("syscalls:" in line for line in lines), lines[-1]),
           (False, False, "FAIL cpython canary: print FAIL (why)"))
    expected = canary.COMMANDS[-1][2]
    expect("all checks passed", bool(re.search(f"^{expected}$", "checks: 10 of 10 ok")), True)
    expect("a check failed", bool(re.search(f"^{expected}$", "checks: 9 of 10 ok")), False)


class Console:
    """A session whose guest answers a typed command at once."""

    def __init__(self, output):
        self.text, self.output, self.timeouts = b"", output, 0

    def normalized(self):
        return self.text

    def send(self, line):
        self.text += line + self.output

    def closed(self):
        return False

    def wait_for(self, predicate, seconds, **_):
        found = predicate(self.text)
        self.timeouts += not found
        return found


def check_follow(directory):
    args = Namespace(progress_seconds=15, stall_seconds=2, limit_seconds=5)
    command = canary.Command("print", ["python3", "-c", "print(42)"], "42")
    log = reader.SyscallLog(directory / "no.log", PROBE)
    for status, verdict in ((0, "PASS"), (1, "FAIL")):
        console = Console(f"42\n\ncanary-end-1-{status}\n~ # \x1b[6n".encode("ascii"))
        with patch.object(canary.churn, "shell_resync", return_value=True):
            outcome = canary.follow(console, log, 1, command, args, TABLE)
        expect(f"a command that ends with {status}", outcome.verdict, verdict)
        # The prompt's line starts with the marker's newline: looking behind it
        # cost every command the whole 10 s of the wait.
        expect("its prompt is seen", console.timeouts, 0)


def check_pages(directory):
    page = directory / "pages" / canary.PAGE[1:]
    page.parent.mkdir(parents=True)
    page.write_bytes(b"page\n" * 20000)
    command = canary.usual_commands(directory / "pages")[-1]
    expect("a page that nobody asked for", command.problem(0, "checks: 2 of 2 ok"),
           "exit status 0, but the host server was asked for []")

    def ask(path):
        connection = http.client.HTTPConnection(canary.LOOPBACK, command.pages.server_port)
        with contextlib.closing(connection):
            connection.request("GET", path)
            return connection.getresponse().read()
    expect("the page", ask(canary.PAGE), page.read_bytes())
    expect("the page was asked for", command.problem(0, "checks: 2 of 2 ok"), None)
    with contextlib.redirect_stderr(io.StringIO()):
        ask("/other")
    expect("another page is not the page",
           "GET /other HTTP/1.1" in command.problem(0, "checks: 2 of 2 ok"), True)
    try:
        canary.socket.create_connection(command.pages.closed.getsockname())
        refused = False
    except ConnectionRefusedError:
        refused = True
    expect("the other port is closed", refused, True)


def small_tree(symbolic):
    tree = image.Tree()
    tree.directory("lib")
    tree.file("lib/libz.so.1.4", b"\x7fELF" + bytes(5000) + b"end", 0o755, 1781000001)
    tree.links = image.links_of(symbolic, tree)
    for path, text in image.ETC.items():
        tree.file(path, text.encode("ascii"))
    tree.add_parents()
    return tree


def refusal(function, *arguments):
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            function(*arguments)
    except image.ImageError as error:
        return str(error)
    return None


def check_image(directory):
    chain = {"lib/libz.so.1": "libz.so.1.4", "lib/libz.so": "/lib/libz.so.1"}
    tree = small_tree(chain)
    expect("a chain of links", tree.links,
           {"lib/libz.so.1": "lib/libz.so.1.4", "lib/libz.so": "lib/libz.so.1.4"})
    expect("a link to nothing",
           "names no file" in refusal(small_tree, {"lib/a": "../../outside"}), True)
    expect("a member outside the tree",
           "leaves the tree" in refusal(image.member_path, "../etc/passwd"), True)
    digests = set()
    for name in ("first", "second"):
        stage, out = directory / name, directory / f"{name}.img"
        image.write_stage(tree, stage)
        # Four block groups, as an image larger than 8 MiB has.
        image.make_image(tree, stage, out, 32)
        image.verify_image(tree, out)
        digests.add(image.sha256_of(out))
    expect("the image is reproducible", len(digests), 1)
    tree.entries["lib/libz.so.1.4"] = (0o755, 1781000002, tree.entries["lib/libz.so.1.4"][2])
    expect("verify sees a wrong mtime",
           "mtime" in refusal(image.verify_image, tree, directory / "first.img"), True)


def check_pyc():
    source, mtime = b"x = 1\n", 1781000001
    headers = [(struct.pack("<IIII", 3627, 0, mtime, len(source)), "mtime")]
    if sys.version_info >= (3, 11):
        headers.append((struct.pack("<II", 3627, 3) + image._imp.source_hash(3627, source),
                        "source hash"))
    for header, kind in headers:
        tree = image.Tree()
        tree.file("lib/m.py", source, 0o644, mtime)
        tree.file("lib/__pycache__/m.cpython-314.pyc", header + b"code")
        counts, problems = image.pyc_problems(tree)
        expect(f".pyc checked by {kind}", (counts[kind], problems), (1, []))
        tree.entries["lib/m.py"] = (0o644, mtime + 1, b"x = 2\n")
        counts, problems = image.pyc_problems(tree)
        expect(f"stale .pyc by {kind}", (sum(counts.values()), len(problems)), (0, 1))


def check_fetch(directory):
    """The caches in front of fetch_pinned.sh, whose own controls are in
    check_pinned_downloads.py."""
    empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    first, second = directory / "one", directory / "two"
    second.mkdir()
    (second / "p-1.apk").write_bytes(b"")
    url = "https://example.invalid/p-1.apk"
    asked = []

    def fetch_pinned(command, **_):
        asked.append(command)
        Path(command[3]).write_bytes(b"")
        return image.subprocess.CompletedProcess(command, 0)

    with (patch.object(image.subprocess, "run", side_effect=fetch_pinned) as run,
          contextlib.redirect_stderr(io.StringIO())):
        expect("a cached package", image.fetch(url, empty, [first, second]),
               second / "p-1.apk")
        expect("a cached package is not fetched", asked, [])
        (second / "p-1.apk").write_bytes(b"changed")
        expect("a changed package is fetched again", image.fetch(url, empty, [first, second]),
               first / "p-1.apk")
        expect("the fetch", asked,
               [[str(image.FETCH), url, empty, str(first / "p-1.apk")]])
        run.side_effect = lambda command, **_: image.subprocess.CompletedProcess(command, 1)
        problem = refusal(image.fetch, url, "0" * 64, [first])
    expect("a package that no place has", "cannot get p-1.apk" in problem, True)


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="takibi-cpython-controls-") as scratch:
        directory = Path(scratch)
        log = check_syscall_log(directory)
        check_verdicts(log)
        with contextlib.redirect_stdout(io.StringIO()):
            check_follow(directory)
        check_pages(directory)
        check_image(directory)
        check_pyc()
        check_fetch(directory)
    report_pass("cpython-canary-controls",
                f"{len(CHECKED)} readings of planted logs, commands, packages and images",
                readings=len(CHECKED))
    return 0


if __name__ == "__main__":
    sys.exit(main())
