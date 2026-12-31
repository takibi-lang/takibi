#!/usr/bin/env python3
"""What host Linux does with a static program at a fixed address (ET_EXEC).

GitHub issue #2495: kernel/SYSCALLS.md and kernel/MEMORY_MAP.md say where
Takibi's execve differs from Linux for such a file. This asks the host's own
kernel, so the files are x86-64: fs/binfmt_elf.c is one source for every
architecture. qemu-aarch64 would show qemu's loader instead.

Where the user's addresses end depends on the host: 47 bits with 4-level
paging, 56 with 5-level (the CPU flag la57, which Linux clears when it does
not use it). Some GitHub runners have it, and there 0x7FFFFFFFF000 is an
ordinary user address.

Each case is one small file, run once. The program exits with 0 when AT_PHDR
and AT_ENTRY are what the case says and the heap starts at or above the first
page after the image (Linux may move it up at random).

Usage: elf_fixed_linux.py    (make linuxcheck runs it)
"""

import errno
import platform
import signal
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ET_EXEC = 2
PT_LOAD = 1
USUAL = 0x400000
HEADERS = 64 + 2 * 56
CODE = 0x200


def program(table: int, entry: int, end: int) -> bytes:
    """x86-64: check the auxiliary vector and brk(0), then exit."""
    def imm64(register: bytes, value: int) -> bytes:
        return register + struct.pack("<Q", value)

    checks = (
        b"\x49\x89\xe0"                          # mov r8, rsp
        b"\x49\x8b\x00"                          # mov rax, [r8]
        b"\x4d\x8d\x44\xc0\x10"                  # lea r8, [r8 + rax*8 + 16]
        b"\x49\x8b\x00\x49\x83\xc0\x08"          # 1: rax = *r8; r8 += 8
        b"\x48\x85\xc0\x75\xf4"                  # test rax, rax; jnz 1b
        b"\x45\x31\xc9\x45\x31\xd2"              # r9 = 0; r10 = 0
        b"\x49\x8b\x00\x49\x8b\x50\x08"          # 2: rax = key; rdx = value
        b"\x49\x83\xc0\x10"                      # r8 += 16
        b"\x48\x83\xf8\x03\x4c\x0f\x44\xca"      # key 3 (AT_PHDR): r9 = value
        b"\x48\x83\xf8\x09\x4c\x0f\x44\xd2"      # key 9 (AT_ENTRY): r10 = value
        b"\x48\x85\xc0\x75\xe0")                 # test rax, rax; jnz 2b
    exit_tail = b"\xb8\x3c\x00\x00\x00\x0f\x05"  # exit(edi)
    code = checks
    for number, compare in ((2, imm64(b"\x48\xb8", table) + b"\x4c\x39\xc8"),
                            (3, imm64(b"\x48\xb8", entry) + b"\x4c\x39\xd0")):
        # cmp; je past the exit
        code += compare + b"\x74\x0c" + b"\xbf" + struct.pack("<I", number) + exit_tail
    code += b"\xb8\x0c\x00\x00\x00\x31\xff\x0f\x05"           # brk(0)
    code += imm64(b"\x48\xba", (end + 4095) & ~4095 & (1 << 64) - 1)
    code += b"\x48\x39\xd0\x73\x0c" + b"\xbf" + struct.pack("<I", 6) + exit_tail
    return code + b"\x31\xff" + exit_tail


def image(address: int, flags: int = 5, size: int | None = None,
          second: tuple[int, int] | None = None, headers_loaded: bool = True,
          twice: bool = False) -> bytes:
    """One PT_LOAD of the whole file at `address`; `second` is an address and a
    size of a zero-filled one. Without headers_loaded it starts at the code.
    With `twice` the same PT_LOAD stands there two times."""
    offset = 0 if headers_loaded else CODE
    entry = address + CODE - offset
    table = address + 64 if headers_loaded else 0
    file_bytes = 0x400 - offset
    size = file_bytes if size is None else size
    end = address + size
    if second is not None:
        end = max(end, sum(second))
    code = program(table, entry, end)
    assert CODE + len(code) <= 0x400
    count = 1 if second is None and not twice else 2
    header = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01" + bytes(9),
                         ET_EXEC, 62, 1, entry, 64, 0, 0, 64, 56, count, 0, 0, 0)
    loads = struct.pack("<IIQQQQQQ", PT_LOAD, flags, offset, address, 0,
                        file_bytes, size, 1)
    if second is not None:
        loads += struct.pack("<IIQQQQQQ", PT_LOAD, 6, 0, second[0], 0, 0, second[1], 1)
    if twice:
        loads += loads
    return (header + loads).ljust(CODE, b"\0") + code.ljust(0x200, b"\0")


RUNS = "runs"
KILLED = "killed"
def user_address_end(cpuinfo: str) -> int:
    """The host's TASK_SIZE_MAX (arch/x86/include/asm/page_64.h): the first
    address that is no user's."""
    for line in cpuinfo.splitlines():
        name, _, value = line.partition(":")
        if name.strip() == "flags":
            return (1 << (56 if "la57" in value.split() else 47)) - 4096
    raise SystemExit("elf-fixed-linux: FAIL /proc/cpuinfo has no flags line")


def cases(end: int):
    return (
        ("at the usual address", image(USUAL), RUNS),
        ("a heap after a zero-filled segment", image(USUAL, second=(0x500000, 0x2345)), RUNS),
        ("no segment holds the table: AT_PHDR is 0",
         image(USUAL + CODE, headers_loaded=False), RUNS),
        ("writable and executable", image(USUAL, flags=7), RUNS),
        ("two segments in the same page", image(USUAL, twice=True), RUNS),
        ("at address 0", image(0), KILLED),
        ("past the user's addresses", image(end), KILLED),
        ("in the kernel's half", image(0xFFFF800000000000), KILLED),
        ("a size past 2^64", image(USUAL, size=0xFFFFFFFFFFFFFFF0), KILLED),
    )


def run(path: Path) -> str:
    try:
        status = subprocess.run([str(path)], timeout=20).returncode
    except OSError as error:
        return f"execve answers {errno.errorcode.get(error.errno, error.errno)}"
    if status == 0:
        return RUNS
    if status in (-signal.SIGSEGV, -signal.SIGKILL):
        return KILLED
    return f"status {status}"


def main() -> int:
    if platform.machine() != "x86_64" or platform.system() != "Linux":
        print("elf-fixed-linux: FAIL needs an x86-64 Linux host")
        return 1
    end = user_address_end(Path("/proc/cpuinfo").read_text())
    checked = cases(end)
    failed = 0
    with tempfile.TemporaryDirectory() as directory:
        for number, (name, content, expected) in enumerate(checked):
            path = Path(directory) / str(number)
            path.write_bytes(content)
            path.chmod(0o755)
            found = run(path)
            if found != expected:
                print(f"elf-fixed-linux: FAIL {name}: {found}, expected {expected} "
                      f"(user addresses end at {end:#x}, "
                      f"Linux {platform.release()})")
                failed += 1
    if failed:
        return 1
    print(f"PASS  elf-fixed-linux: {len(checked)} programs at fixed addresses "
          f"(host Linux, user addresses end at {end:#x})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
