#!/usr/bin/env python3
"""Read every guest syscall and its answer from QEMU's own log (GitHub issue #2367).

The kernel records the syscall numbers it does not implement (DDB `unimpl`,
kernel/kernel/syscall_unimplemented.tkb). It records neither an EINVAL nor an
ENOSYS that a known syscall answers for an argument it does not support, and
DDB cannot be asked once a guest has stopped. This reads both from outside
the kernel, which stays the production image, unchanged.

`-d cpu` makes QEMU log the registers each time it enters a translated block,
and `-dfilter` limits that to chosen addresses. Two of them are enough, both
in the path every EL0 syscall takes (kernel/arch/arm64/kernel/user_entry.S):

- the entry of kernel_syscall_dispatch: x1 is the number, x2 to x6 the first
  five arguments, x7 the address of the saved user frame;
- the instruction after the call to it in el0_sync_body: x0 is the action
  (1 is "resume the caller"), x1 the answer, sp the same frame.

The frame's address pairs the two, so calls of several processes on several
CPUs may interleave. A QEMU without -d has no such log and pays nothing.

Limits. A call that blocks (action 5) or must wait (action 6) is dispatched
again when it is woken: it is reported once, with its last answer. If its
waker gave the answer instead, it is reported as blocked. A successful execve does not come back
through the second address, nor does a call that is still in the kernel; both
are reported as "no return". The sixth argument is not in a register at the
first one.

`qemu_syscall_log.py KERNEL_ELF` prints the options for that kernel;
`qemu_syscall_log.py KERNEL_ELF LOG` prints the calls in a log.
"""

import collections
from pathlib import Path
import re
import subprocess
import sys

REPO_ROOT = Path(__file__).resolve().parent.parent
ARGUMENT_TABLE = REPO_ROOT / "kernel" / "LINUX_SYSCALL_ARGS.tsv"
DISPATCH = "kernel_syscall_dispatch"
ENTRY = "el0_sync_body"
RESUME, BLOCK, WAIT_INTERRUPT = 1, 5, 6
# SyscallAction in the same order as user_entry.S's table.
ACTION_NAMES = {2: "init exited", 3: "the child runs first", 4: "exited",
                BLOCK: "blocked", WAIT_INTERRUPT: "waiting"}
ERRNO_NAMES = {1: "EPERM", 2: "ENOENT", 3: "ESRCH", 4: "EINTR", 5: "EIO", 7: "E2BIG",
               8: "ENOEXEC", 9: "EBADF", 10: "ECHILD", 11: "EAGAIN", 12: "ENOMEM",
               13: "EACCES", 14: "EFAULT", 16: "EBUSY", 17: "EEXIST", 20: "ENOTDIR",
               21: "EISDIR", 22: "EINVAL", 24: "EMFILE", 25: "ENOTTY", 28: "ENOSPC",
               29: "ESPIPE", 32: "EPIPE", 34: "ERANGE", 36: "ENAMETOOLONG", 38: "ENOSYS",
               39: "ENOTEMPTY", 88: "ENOTSOCK", 95: "EOPNOTSUPP", 97: "EAFNOSUPPORT",
               110: "ETIMEDOUT"}
EINVAL, ENOSYS = 22, 38

Probe = collections.namedtuple("Probe", "entry answer")


def tool(*argv) -> str:
    return subprocess.run(argv, check=True, capture_output=True, text=True,
                          stdin=subprocess.DEVNULL).stdout


def probe_addresses(elf) -> Probe:
    """The two addresses in this kernel, or ValueError when its shape changed."""
    symbols = {}
    for line in tool("llvm-nm-20", str(elf)).splitlines():
        fields = line.split()
        if len(fields) == 3 and fields[2] in (DISPATCH, ENTRY):
            symbols[fields[2]] = int(fields[0], 16)
    missing = [name for name in (DISPATCH, ENTRY) if name not in symbols]
    if missing:
        raise ValueError(f"{elf} has no symbol {' or '.join(missing)}")
    text = tool("llvm-objdump-20", "-d", "--no-show-raw-insn",
                f"--start-address={symbols[ENTRY]:#x}",
                f"--stop-address={symbols[ENTRY] + 0x400:#x}", str(elf))
    calls = re.findall(rf"^\s*([0-9a-f]+):\s+bl\s+0x{symbols[DISPATCH]:x}\b", text, re.M)
    if len(calls) != 1:
        raise ValueError(f"{ENTRY} in {elf} calls {DISPATCH} {len(calls)} times, not once; "
                         "this script needs the change in user_entry.S")
    return Probe(symbols[DISPATCH], int(calls[0], 16) + 4)


def qemu_options(probe: Probe, log) -> list[str]:
    """nochain: a block QEMU jumped to directly from another is not logged."""
    return ["-d", "cpu,nochain", "-dfilter",
            f"{probe.entry:#x}+4,{probe.answer:#x}+4", "-D", str(log)]


def argument_table(path=ARGUMENT_TABLE) -> dict:
    """number -> (name, argument names), as Linux names them."""
    table = {}
    for line in Path(path).read_text(encoding="ascii").splitlines():
        if line.startswith("#") or not line.strip():
            continue
        fields = line.split("\t")
        table[int(fields[0])] = (fields[1], [a for a in fields[3].split(",") if a not in ("", "-")])
    return table


class Call:
    __slots__ = ("number", "arguments", "action", "value", "frame", "retries")

    def __init__(self, number, arguments, frame):
        self.number, self.arguments, self.frame = number, arguments, frame
        self.action = self.value = None
        self.retries = 0

    def errno(self):
        """The error number the call answered, or None."""
        if self.action == RESUME and self.value >= 2 ** 64 - 4095:
            return 2 ** 64 - self.value
        return None

    def describe(self, table) -> str:
        """`NAME(first=0x1, ...)`: at most five arguments, those Linux names."""
        name, names = table.get(self.number, (f"syscall_{self.number}", ["x0", "x1", "x2"]))
        return name + "(" + ", ".join(
            f"{argument}={value:#x}" for argument, value in zip(names, self.arguments)) + ")"

    def answer(self) -> str:
        if self.action is None:
            return "no return"
        if self.action == RESUME:
            error = self.errno()
            return (f"{self.value:#x}" if error is None
                    else f"-{ERRNO_NAMES.get(error, error)}")
        return ACTION_NAMES.get(self.action, f"action {self.action}")


REGISTER = re.compile(r"\b(PC|SP|X\d\d)=([0-9a-f]{16})")


class SyscallLog:
    """Reads a log that may still be growing. calls is in order of entry."""

    def __init__(self, path, probe: Probe):
        self.path, self.probe = Path(path), probe
        self.offset = 0
        self.partial = ""
        self.registers = {}
        self.calls = []
        self.open = {}

    def poll(self) -> int:
        """Take what has arrived since the last call. The number of calls so far."""
        try:
            with open(self.path, "rb") as handle:
                handle.seek(self.offset)
                data = handle.read()
        except FileNotFoundError:
            return len(self.calls)
        self.offset += len(data)
        lines = (self.partial + data.decode("ascii", "replace")).split("\n")
        self.partial = lines.pop()
        for line in lines:
            found = REGISTER.findall(line)
            if found and found[0][0] == "PC":
                self.registers = {}
            self.registers.update((name, int(value, 16)) for name, value in found)
            # SP is the last register of a dump.
            if "SP" in self.registers and "PC" in self.registers:
                self._block(self.registers)
                self.registers = {}
        return len(self.calls)

    def _block(self, registers):
        if registers["PC"] == self.probe.entry:
            number = registers["X01"]
            arguments = [registers[f"X{index:02d}"] for index in range(2, 7)]
            frame = registers["X07"]
            previous = self.open.get(frame)
            if (previous is not None and previous.action in (BLOCK, WAIT_INTERRUPT) and
                    previous.number == number and previous.arguments == arguments):
                previous.retries += 1
                previous.action = None
                return
            call = Call(number, arguments, frame)
            self.open[frame] = call
            self.calls.append(call)
        elif registers["PC"] == self.probe.answer:
            # A fault that ends a process branches here too, from another
            # call; the link register tells the two apart.
            call = self.open.get(registers["SP"])
            if call is not None and registers["X30"] == self.probe.answer:
                call.action, call.value = registers["X00"], registers["X01"]


def answers(calls, error: int, table) -> list[str]:
    """`nr=25 fcntl(fd=0x3, cmd=0x4, arg=0x800) x2`, one per distinct call.

    Calls are the same when their number and small arguments are: a pointer
    differs between two calls that ask for the same thing.
    """
    seen = collections.Counter()
    first = {}
    for call in calls:
        if call.errno() != error:
            continue
        key = (call.number, tuple(value if value < 65536 or value > 2 ** 63 else None
                                  for value in call.arguments))
        seen[key] += 1
        first.setdefault(key, call)
    return [f"nr={call.number} {call.describe(table)}"
            + (f" x{seen[key]}" if seen[key] > 1 else "") for key, call in first.items()]


def listing(calls, table) -> str:
    return "".join(f"{call.frame:#x} {call.number:3d} {call.describe(table)} = {call.answer()}\n"
                   for call in calls)


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print("usage: qemu_syscall_log.py KERNEL_ELF [LOG]", file=sys.stderr)
        return 2
    try:
        probe = probe_addresses(sys.argv[1])
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    if len(sys.argv) == 2:
        print(" ".join(qemu_options(probe, "syscalls.log")))
        return 0
    log = SyscallLog(sys.argv[2], probe)
    log.poll()
    sys.stdout.write(listing(log.calls, argument_table()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
