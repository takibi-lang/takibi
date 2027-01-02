#!/usr/bin/env python3
"""The kernel's hand-copied user ABI numbers are Linux's.

GitHub issue #2739. The expected side is not in the tree: the installed Linux
uapi headers are read by the host's C compiler, one _Static_assert for each
number. They are the host's own (/usr/include, linux-libc-dev, which the C
library's headers depend on) and arm64's (/usr/aarch64-linux-gnu/include,
Ubuntu's linux-libc-dev-arm64-cross); --arm64-include names another copy of
the latter. A missing header fails the check. No header text and no table of
Linux's values is copied here; the tables below hold names. The uapi values are
a binary interface, so any header version that has a name gives its value.

Compared:

- every `const` and `let` in kernel/ (kernel/tests aside) whose name is
  LINUX_<NAME>, with <NAME>; and any other with a literal value whose whole
  name is a macro of those headers. EXPRESSION below spells a name that the
  headers spell otherwise; NOT_IN_UAPI names those that no uapi header has.
- AARCH64_NR_<NAME> with __NR_<name> of arm64's asm/unistd.h.
- the SIGFRAME_<NAME> constants of kernel/arch/arm64 (SIGNAL_FRAME): the
  offsets of arm64's struct ucontext, sigcontext and fpsimd_context behind a
  siginfo, and the values that go with them. Those of kernel/arch/amd64
  (AMD64_SIGNAL_FRAME): x86-64's struct ucontext between the restorer and the
  siginfo, the area of struct _xstate above them, and the RFLAGS bits.
- the structs of kernel/arch that RECORDS names (LinuxStat, and amd64's
  records of a signal frame): every field needs a static_assert of its offset,
  and each offset and the size are compared with Linux's struct. The compiler
  holds the struct to the assertions.
- the per-ABI layout functions of kernel/lib/user_abi*.tkb and struct
  LinuxStatx, as linux_user/user_abi_linux prints them.

The views: "arm64" is arm64's own headers, "riscv32" asm-generic with a 32-bit
long and 8-byte aligned 64-bit integers (the compiler's -m32 -malign-double),
"x86_64" the host's own asm headers. Code outside kernel/arch is compared in
all three.

Current limitations (2026-12-27). Keep this list current as call sites
change; a limitation that goes stale is worse than none.
- riscv's own asm headers are not read: that riscv takes asm-generic for every
  name and record is trusted, and its signal frame is compared with nothing.
- The host's gcc (x86-64) lays out arm64's records; that AArch64 gives the same
  layout for them is trusted. So is the frame's part that no uapi header says
  (arch/arm64/kernel/signal.c): siginfo first and the ucontext after it, and
  the FPSIMD record first in sigcontext's __reserved. Of amd64's frame
  (arch/x86/include/asm/sigframe.h and signal.c): the restorer, the ucontext
  and the siginfo in that order, where the area lies from the frame, the bits
  that rt_sigreturn takes and those that a handler starts without.
  linux_user/amd64_signal_frame holds these against the running kernel.
- Not seen at all: a value or an offset written as a number inside an
  expression or a call (most writers of kernel/kernel/syscall.tkb but stat and
  statx; the register counts of the signal frame), a constant whose name is
  neither LINUX_ nor a macro (nor SIGFRAME_ for arm64 and amd64), and the
  riscv32 call numbers.
- That a constant is used where Linux means that name is not checked.

Usage: buildcheck_user_abi_linux.py [--arm64-include DIR] <user_abi_linux.exe>
The controls run first: planted wrong numbers, each of which must be refused.
"""

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile

from pass_line import report_pass
from source_scan import code_only, kernel_tree, per_file

ROOT = pathlib.Path(__file__).resolve().parent.parent
# The controls scan every file once more each; the code of a file is kept.
code_of = per_file(code_only)

LINUX_STAT_FILE = "kernel/arch/arm64/kernel/user_stat.tkb"

# view -> (compiler flags, whose asm/ headers: "arm64" for a header tree of its
# own, "generic" for the host's with asm/ taken from asm-generic/, "host")
VIEWS = {
    "arm64": (("-m64",), "arm64"),
    "riscv32": (("-m32", "-malign-double"), "generic"),
    "x86_64": (("-m64",), "host"),
}
ARM64_INCLUDE = "/usr/aarch64-linux-gnu/include"
ARM64_PACKAGE = "linux-libc-dev-arm64-cross"
# Headers that only a tree of arm64's own has (asm/) or that show it is whole.
ARM64_PROBE = ("asm/fcntl.h", "asm/signal.h", "asm/sigcontext.h",
               "asm/ucontext.h", "asm/unistd.h", "linux/types.h")
VIEW_OF_ARCH = {"arm64": "arm64", "riscv": "riscv32", "amd64": "x86_64"}
VIEW_OF_ABI = {"lp64": ("arm64", "x86_64"), "ilp32": ("riscv32",)}

# The asm/ headers that the generic view takes from asm-generic/. The others
# (types, bitsperlong, posix_types) follow the compiler's word size.
GENERIC_ASM = ("auxvec", "errno", "fcntl", "ioctl", "ioctls", "mman", "param",
               "poll", "resource", "siginfo", "signal", "socket", "sockios",
               "stat", "statfs", "termbits", "termios", "unistd")
HEADERS = (
    "linux/types.h", "linux/auxvec.h", "linux/elf.h", "linux/errno.h",
    "linux/eventfd.h", "linux/eventpoll.h", "linux/fb.h", "linux/fcntl.h",
    "linux/fs.h", "linux/futex.h", "linux/in.h", "linux/in6.h",
    "linux/limits.h", "linux/magic.h", "linux/membarrier.h", "linux/mman.h",
    "linux/poll.h", "linux/prctl.h", "linux/random.h", "linux/reboot.h",
    "linux/resource.h", "linux/sched.h", "linux/signal.h", "linux/stat.h",
    "linux/sysinfo.h", "linux/time.h", "linux/time_types.h", "linux/uio.h",
    "linux/utsname.h", "linux/wait.h", "asm/ioctls.h", "asm/socket.h",
    "asm/statfs.h", "asm/termbits.h",
)
# struct stat is not asked of the host view: its asm/stat.h has another, and
# linux/stat.h does not take it in.
GENERIC_HEADERS = ("asm/stat.h", "asm/unistd.h")
# arm64's signal frame; asm/ptrace.h gives the PSTATE bits.
ARM64_HEADERS = ("asm/sigcontext.h", "asm/ucontext.h", "asm/ptrace.h")
# x86-64's, the host's own.
AMD64_HEADERS = ("asm/sigcontext.h", "asm/ucontext.h", "asm/processor-flags.h")

# A kernel name that the headers spell otherwise, as a C expression.
CLONE_THREAD_SHARES = ("CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | "
                       "CLONE_THREAD")
EXPRESSION = {
    "LINUX_CLONE_THREAD_SHARES": CLONE_THREAD_SHARES,
    "LINUX_CLONE_THREAD_MAY": CLONE_THREAD_SHARES + " | CLONE_SYSVSEM | "
        "CLONE_DETACHED | CLONE_SETTLS | CLONE_PARENT_SETTID | "
        "CLONE_CHILD_CLEARTID",
    # x86-64 alone packs struct epoll_event, to 12 bytes.
    "LINUX_EPOLL_EVENT_BYTES":
        "sizeof(struct { __poll_t events; __u64 data; })",
    "LINUX_ID_KEEP": "(unsigned int)-1",
    "LINUX_MAP_PRIVATE_ANONYMOUS": "MAP_PRIVATE | MAP_ANONYMOUS",
    "LINUX_MEMBARRIER_GLOBAL": "MEMBARRIER_CMD_GLOBAL",
    "LINUX_MEMBARRIER_PRIVATE_EXPEDITED": "MEMBARRIER_CMD_PRIVATE_EXPEDITED",
    "LINUX_MEMBARRIER_REGISTER_PRIVATE_EXPEDITED":
        "MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED",
    "LINUX_NO_FD": "-1",
    "LINUX_O_CREAT_WRONLY": "O_CREAT | O_WRONLY",
    "LINUX_O_MUTATING": "O_CREAT | O_TRUNC",
    "LINUX_PROT_READ_WRITE": "PROT_READ | PROT_WRITE",
    "LINUX_SETFL_UNSERVED": "O_APPEND | FASYNC | O_DIRECT | O_NOATIME",
    "LINUX_SIGINFO_BYTES": "sizeof(siginfo_t)",
    # An int of siginfo, written as a 32-bit word.
    "LINUX_SI_TKILL": "(unsigned int)SI_TKILL",
    "LINUX_SOCK_FLAGS": "O_CLOEXEC | O_NONBLOCK",
    "SI_TKILL": "(unsigned int)SI_TKILL",
    "LINUX_STATX_RESERVED": "STATX__RESERVED",
    "ELF32_EM_RISCV": "EM_RISCV",
    "ELF_EM_AARCH64": "EM_AARCH64",
    "ELF_ET_DYN": "ET_DYN",
    "ELF_ET_EXEC": "ET_EXEC",
    "ELF_PT_INTERP": "PT_INTERP",
    "ELF_PT_LOAD": "PT_LOAD",
    "FLOCK_BYTES": "__BITS_PER_LONG == 64 ? sizeof(struct flock) : "
        "sizeof(struct flock64)",
    "FLOCK_READ": "F_RDLCK",
    "FLOCK_UNLOCK": "F_UNLCK",
    "FLOCK_WRITE": "F_WRLCK",
    "FUTEX_EVERY_WAITER": "FUTEX_BITSET_MATCH_ANY",
    "IOV_MAX": "UIO_MAXIOV",
    "PROCESS_SIGALRM": "SIGALRM",
    "SIGNAL_SS_DISABLE": "SS_DISABLE",
    "SYSCALL_CLD_EXITED": "CLD_EXITED",
    "SYSCALL_CLD_KILLED": "CLD_KILLED",
    "STATX_FILLED": "STATX_TYPE | STATX_MODE | STATX_NLINK | STATX_UID | "
        "STATX_GID | STATX_INO | STATX_SIZE | STATX_BLOCKS",
    "SYSCALL_NAME_MAX": "NAME_MAX",
    "SYSCALL_PATH_MAX": "PATH_MAX",
    "TERMINAL_CFLAG_BASE": "B115200 | CS8 | CREAD | CLOCAL",
    "TERMINAL_IFLAG_MASK": "ICRNL | IXON | IXOFF | BRKINT",
    "TERMINAL_LFLAG_MASK": "ISIG | ICANON | ECHO | ECHOE | ECHOK | ECHONL | "
        "ECHOCTL | ECHOKE | IEXTEN",
    "TERMINAL_OFLAG_MASK": "OPOST | ONLCR",
    "TERMINAL_TERMIOS_BYTES": "sizeof(struct termios)",
    "UTSNAME_FIELD_SIZE": "__NEW_UTS_LEN + 1",
}
NOT_IN_UAPI = {
    "LINUX_AF_INET": "include/linux/socket.h",
    "LINUX_AF_INET6": "include/linux/socket.h",
    "LINUX_AF_UNIX": "include/linux/socket.h",
    "LINUX_DT_LNK": "include/linux/fs_types.h",
    "LINUX_EPOLL_MAXEVENTS": "EP_MAX_EVENTS, fs/eventpoll.c",
    "LINUX_ERRNO_FLOOR": "MAX_ERRNO, include/linux/err.h",
    "LINUX_MSG_CMSG_CLOEXEC": "include/linux/socket.h",
    "LINUX_MSG_CTRUNC": "include/linux/socket.h",
    "LINUX_MSG_DONTWAIT": "include/linux/socket.h",
    "LINUX_MSG_NOSIGNAL": "include/linux/socket.h",
    "LINUX_MSG_PEEK": "include/linux/socket.h",
    "LINUX_MSG_WAITALL": "include/linux/socket.h",
    "LINUX_R_OK": "unistd.h of the C library",
    "LINUX_SOCK_DGRAM": "include/linux/net.h",
    "LINUX_SOCK_MAX": "include/linux/net.h",
    "LINUX_SOMAXCONN": "include/linux/socket.h",
    "LINUX_SPLICE_F_ALL": "include/linux/splice.h",
    "LINUX_SPLICE_F_NONBLOCK": "include/linux/splice.h",
    "LINUX_ST_VALID": "include/linux/statfs.h",
    "LINUX_SYSLOG_ACTION_READ_ALL": "include/linux/syslog.h",
    "LINUX_SYSLOG_ACTION_SIZE_BUFFER": "include/linux/syslog.h",
    "SIGFRAME_SIGINFO": "struct rt_sigframe, arch/arm64/kernel/signal.c",
}
# A name of a Linux macro that the kernel uses for something else.
NOT_LINUX = {
    "LINUX_MSG_RECEIVE_SERVED": "the flags that a receive takes here",
    "IP_TTL": "an offset in the IPv4 header, not the socket option",
    "IP_PROTOCOL": "an offset in the IPv4 header, not the socket option",
    "IP_CHECKSUM": "an offset in the IPv4 header, not the socket option",
}

# A SIGFRAME_ constant of kernel/arch/arm64 -> what arm64's headers say. The
# frame is struct rt_sigframe of arch/arm64/kernel/signal.c, which is no uapi
# struct: a siginfo and then a ucontext.
_UCONTEXT = "sizeof(siginfo_t)"
_MCONTEXT = f"{_UCONTEXT} + __builtin_offsetof(struct ucontext, uc_mcontext)"
_FPSIMD = f"{_MCONTEXT} + __builtin_offsetof(struct sigcontext, __reserved)"


def _fpsimd(field):
    return f"{_FPSIMD} + __builtin_offsetof(struct fpsimd_context, {field})"


SIGNAL_FRAME = {
    "SIGFRAME_SIZE": f"{_UCONTEXT} + sizeof(struct ucontext)",
    "SIGFRAME_UCONTEXT": _UCONTEXT,
    "SIGFRAME_UC_STACK":
        f"{_UCONTEXT} + __builtin_offsetof(struct ucontext, uc_stack)",
    "SIGFRAME_UC_SIGMASK":
        f"{_UCONTEXT} + __builtin_offsetof(struct ucontext, uc_sigmask)",
    "SIGFRAME_REGS": f"{_MCONTEXT} + __builtin_offsetof(struct sigcontext, regs)",
    "SIGFRAME_SP": f"{_MCONTEXT} + __builtin_offsetof(struct sigcontext, sp)",
    "SIGFRAME_PC": f"{_MCONTEXT} + __builtin_offsetof(struct sigcontext, pc)",
    "SIGFRAME_PSTATE":
        f"{_MCONTEXT} + __builtin_offsetof(struct sigcontext, pstate)",
    "SIGFRAME_FPSIMD": _FPSIMD,
    "SIGFRAME_FPSIMD_SIZE_AT": _fpsimd("head.size"),
    "SIGFRAME_FPSR": _fpsimd("fpsr"),
    "SIGFRAME_FPCR": _fpsimd("fpcr"),
    "SIGFRAME_VREGS": _fpsimd("vregs"),
    "SIGFRAME_FPSIMD_MAGIC": "FPSIMD_MAGIC",
    "SIGFRAME_FPSIMD_SIZE": "sizeof(struct fpsimd_context)",
    # The condition flags.
    "SIGFRAME_PSTATE_USER_BITS":
        "PSR_N_BIT | PSR_Z_BIT | PSR_C_BIT | PSR_V_BIT",
}

# A SIGFRAME_ constant of kernel/arch/amd64 -> what x86-64's headers say. The
# frame is struct rt_sigframe of arch/x86/include/asm/sigframe.h, which is no
# uapi struct: the restorer, a ucontext and a siginfo; the XSAVE area is above
# them (arch/x86/kernel/signal.c, get_sigframe).
_X86_UC = "sizeof(void *)"
_X86_MCONTEXT = f"{_X86_UC} + __builtin_offsetof(struct ucontext, uc_mcontext)"
_X86_INFO = f"{_X86_UC} + sizeof(struct ucontext)"
_X86_RETURN = f"{_X86_INFO} + sizeof(siginfo_t)"
# rsp is 8 modulo 16 below the 64-byte aligned area.
_X86_FPSTATE = f"((({_X86_RETURN}) + 15) & ~15) + 8"


def _x86_uc(field):
    return f"{_X86_UC} + __builtin_offsetof(struct ucontext, {field})"


def _eflags(*names):
    return " | ".join(f"X86_EFLAGS_{name}" for name in names)


AMD64_SIGNAL_FRAME = {
    "SIGFRAME_UCONTEXT": _X86_UC,
    "SIGFRAME_UC_FLAGS": _x86_uc("uc_flags"),
    "SIGFRAME_UC_LINK": _x86_uc("uc_link"),
    "SIGFRAME_UC_STACK": _x86_uc("uc_stack"),
    "SIGFRAME_UC_MCONTEXT": _X86_MCONTEXT,
    "SIGFRAME_UC_SIGMASK": _x86_uc("uc_sigmask"),
    "SIGFRAME_SIGINFO": _X86_INFO,
    "SIGFRAME_RETURN_SIZE": _X86_RETURN,
    "SIGFRAME_FPSTATE": _X86_FPSTATE,
    "SIGFRAME_SIZE":
        f"{_X86_FPSTATE} + sizeof(struct _xstate) + FP_XSTATE_MAGIC2_SIZE",
    # Linux's FIX_EFLAGS, and what handle_signal clears.
    "SIGFRAME_EFLAGS_USER_BITS":
        _eflags("AC", "OF", "DF", "TF", "SF", "ZF", "AF", "PF", "CF", "RF"),
    "SIGFRAME_EFLAGS_HANDLER_CLEARS": _eflags("DF", "RF", "TF"),
}

# Names that an architecture does not have; neutral code uses them only for
# another one.
ABSENT = {"riscv32": ("SA_RESTORER",)}

# struct LinuxStat's field -> struct stat's
STAT_FIELDS = {
    "device": "st_dev", "inode": "st_ino", "mode": "st_mode",
    "links": "st_nlink", "uid": "st_uid", "gid": "st_gid", "rdev": "st_rdev",
    "pad1": "__pad1", "size": "st_size", "block_size": "st_blksize",
    "pad2": "__pad2", "blocks": "st_blocks", "accessed": "st_atime",
    "accessed_nsec": "st_atime_nsec", "modified": "st_mtime",
    "modified_nsec": "st_mtime_nsec", "changed": "st_ctime",
    "changed_nsec": "st_ctime_nsec", "unused4": "__unused4",
    "unused5": "__unused5",
}


def same_names(*names):
    return {name: name for name in names}


# A struct of kernel/arch -> (Linux's struct, its field -> that struct's). A
# size that the kernel asserts is that of Linux's.
RECORDS = {
    "LinuxStat": ("struct stat", STAT_FIELDS),
    "Amd64Sigcontext": ("struct sigcontext", same_names(
        "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "rdi", "rsi",
        "rbp", "rbx", "rdx", "rax", "rcx", "rsp", "rip", "eflags", "cs", "gs",
        "fs", "ss", "err", "trapno", "oldmask", "cr2", "fpstate",
        "reserved1")),
    "Amd64FpSwBytes": ("struct _fpx_sw_bytes", same_names(
        "magic1", "extended_size", "xfeatures", "xstate_size", "padding")),
    "Amd64XsaveArea": ("struct _xstate", {
        "fcw": "fpstate.cwd", "fsw": "fpstate.swd", "ftw": "fpstate.twd",
        "fop": "fpstate.fop", "fip": "fpstate.rip", "fdp": "fpstate.rdp",
        "mxcsr": "fpstate.mxcsr", "mxcsr_mask": "fpstate.mxcsr_mask",
        "st": "fpstate.st_space", "xmm": "fpstate.xmm_space",
        "reserved": "fpstate.reserved2", "sw": "fpstate.sw_reserved",
        "xstate_bv": "xstate_hdr.xfeatures",
        "xcomp_bv": "xstate_hdr.reserved1[0]",
        "reserved_16": "xstate_hdr.reserved1[1]",
        "reserved_24": "xstate_hdr.reserved2", "ymm_high": "ymmh",
    }),
}


def offset(record, field):
    return f"__builtin_offsetof({record}, {field})"


def either(lp64, ilp32):
    return f"__BITS_PER_LONG == 64 ? {lp64} : {ilp32}"


# A row of linux_user/user_abi_linux -> what the headers say.
LAYOUT = {
    "word_bytes": "sizeof(long)",
    "timespec_bytes": "sizeof(struct __kernel_timespec)",
    "timespec_seconds_offset": offset("struct __kernel_timespec", "tv_sec"),
    "timespec_nanoseconds_offset": offset("struct __kernel_timespec", "tv_nsec"),
    # What the kernel reads of tv_nsec: a long (get_timespec64).
    "timespec_nanoseconds_bytes": "sizeof(long)",
    "sigaction_flags_offset": offset("struct sigaction", "sa_flags"),
    "sigaction_mask_offset": offset("struct sigaction", "sa_mask"),
    "sigaction_bytes": "sizeof(struct sigaction)",
    "sigaction_has_restorer": "HAS_RESTORER",
    "sigaction_restorer_offset": offset("struct sigaction", "sa_restorer"),
    "timeval_bytes": "sizeof(struct __kernel_old_timeval)",
    "itimerval_bytes": "sizeof(struct __kernel_old_itimerval)",
    "stack_flags_offset": offset("stack_t", "ss_flags"),
    "stack_size_offset": offset("stack_t", "ss_size"),
    "stack_bytes": "sizeof(stack_t)",
    "siginfo_pid_offset": offset("siginfo_t", "si_pid"),
    "rusage_bytes": "sizeof(struct rusage)",
    "sysinfo_bytes": "sizeof(struct sysinfo)",
    "statfs_bytes": either("sizeof(struct statfs)", "sizeof(struct statfs64)"),
    "statfs_counts_offset": either(offset("struct statfs", "f_blocks"),
                                   offset("struct statfs64", "f_blocks")),
    "statfs_name_offset": either(offset("struct statfs", "f_namelen"),
                                 offset("struct statfs64", "f_namelen")),
    # Whether struct flock's offsets are 64-bit ones.
    "fcntl_locks": "sizeof(((struct flock *)0)->l_start) == 8",
    "elf_program_header_bytes": either("sizeof(Elf64_Phdr)", "sizeof(Elf32_Phdr)"),
    "iovec_bytes": "sizeof(struct iovec)",
    "iovec_base_offset": offset("struct iovec", "iov_base"),
    "iovec_length_offset": offset("struct iovec", "iov_len"),
    "statx_bytes": "sizeof(struct statx)",
}
for _field, _linux in (("mask", "stx_mask"), ("block_size", "stx_blksize"),
                       ("links", "stx_nlink"), ("mode", "stx_mode"),
                       ("inode", "stx_ino"), ("size", "stx_size"),
                       ("sectors", "stx_blocks"),
                       ("rdev_major", "stx_rdev_major"),
                       ("rdev_minor", "stx_rdev_minor")):
    LAYOUT[f"statx_{_field}_offset"] = offset("struct statx", _linux)
# Printed for lp64 only, where the record has sa_restorer.
LP64_ONLY_ROWS = ("sigaction_restorer_offset",)

LAYOUT_FILES = ("kernel/lib/user_abi.tkb", "kernel/lib/user_abi_layout.tkb",
                "kernel/lib/user_abi_words.tkb")
# A user_abi_* function that states no number of a Linux header.
NOT_A_LINUX_VALUE = {
    "user_abi_word_max", "user_abi_store_word", "user_abi_load_word",
    "user_abi_fd_set_bytes", "user_abi_statfs_buffer",
    "user_abi_waits_by_waitid", "user_abi_stats_by_statx",
    "user_abi_u64_argument", "user_abi_mmap_offset", "user_abi_seek_arguments",
    "user_abi_file_position", "user_abi_seek_writes_result",
}

# [ \t] at the start, not \s: comments are blanked to spaces, and `^\s*` would
# cross them again from each of their lines.
CONST_RE = re.compile(r"^[ \t]*(?:private\s+)?(?:const|let)\s+([A-Z][A-Z0-9_]*)\s*:"
                      r"\s*([^=;]+?)\s*=\s*([^;{]+);", re.M)
LITERAL_RE = re.compile(r"(0[xX][0-9A-Fa-f]+|\d+)\Z")
NEGATED_RE = re.compile(r"0\s*-\s*(0[xX][0-9A-Fa-f]+|\d+)\Z")
FIELD_RE = re.compile(r"(\w+)\s*:")
# A condition of a static_assert; its message is a string, which code_only
# blanks, so no `;` is inside.
STATIC_ASSERT_RE = re.compile(r"\bstatic_assert\s*\(([^;]*)\);")


class Entry:
    """One number: where the kernel says it, and what Linux's headers say."""

    def __init__(self, view, expression, value, width, what):
        self.view, self.expression, self.what = view, expression, what
        self.value = value % (1 << width)
        self.mask = (1 << width) - 1

    def assertion(self, ident):
        return (f"_Static_assert(((__UINT64_TYPE__)(__INT64_TYPE__)({self.expression})"
                f" & {self.mask:#x}ULL) == {self.value:#x}ULL, \"abi-{ident}\");")


def width_of(type_name, view):
    fixed = re.match(r"[ui](8|16|32|64)\b", type_name)
    if fixed:
        return int(fixed.group(1))
    return 32 if view == "riscv32" else 64


def views_of(name):
    parts = name.split("/")
    if parts[:2] == ["kernel", "arch"]:
        if parts[2] not in VIEW_OF_ARCH:
            raise SystemExit(f"FAIL user-abi-linux: {name}: no header view for "
                             f"architecture {parts[2]} (VIEW_OF_ARCH)")
        return (VIEW_OF_ARCH[parts[2]],)
    return tuple(VIEWS)


def constant_entries(sources, macros, errnos):
    """(entries, constants no view can compare, names compared)."""
    entries, skipped, names = [], set(), set()
    for name, text in sources.items():
        for match in CONST_RE.finditer(code_of(text)):
            constant, type_name, written = match.groups()
            where = f"{name}: {constant}"
            negated = NEGATED_RE.match(written.strip())
            literal = LITERAL_RE.match(written.strip())
            value = (-int(negated.group(1), 0) if negated
                     else int(literal.group(1), 0) if literal else None)
            views = views_of(name)
            if constant.startswith("AARCH64_NR_"):
                expression, views = f"__NR_{constant[11:].lower()}", ("arm64",)
            elif constant in EXPRESSION:
                expression = EXPRESSION[constant]
            elif (constant.startswith("SIGFRAME_")
                  and name.startswith("kernel/arch/amd64/")):
                if constant not in AMD64_SIGNAL_FRAME:
                    raise SystemExit(f"FAIL user-abi-linux: {where}: no expression "
                                     "for it (AMD64_SIGNAL_FRAME); name it there")
                expression = AMD64_SIGNAL_FRAME[constant]
            elif constant in NOT_IN_UAPI or constant in NOT_LINUX:
                continue
            elif (constant.startswith("SIGFRAME_")
                  and name.startswith("kernel/arch/arm64/")):
                if constant not in SIGNAL_FRAME:
                    raise SystemExit(f"FAIL user-abi-linux: {where}: no expression "
                                     "for it (SIGNAL_FRAME); name it there or in "
                                     "NOT_IN_UAPI")
                expression = SIGNAL_FRAME[constant]
            # LINUX_REBOOT_MAGIC1 is Linux's own name.
            elif constant.startswith("LINUX_") and constant not in macros:
                expression = constant[len("LINUX_"):]
            elif constant in macros:
                expression = constant
            else:
                continue
            if value is None:
                raise SystemExit(f"FAIL user-abi-linux: {where} = {written.strip()}: "
                                 "write a literal or `0 - N`, or name it in "
                                 "NOT_IN_UAPI or NOT_LINUX")
            if expression in errnos:
                expression = f"-({expression})"
            used = set(re.findall(r"\w+", expression))
            compared = False
            for view in views:
                if used & set(ABSENT.get(view, ())):
                    continue
                compared = True
                entries.append(Entry(view, expression, value,
                                     width_of(type_name, view),
                                     f"{where} = {written.strip()}"))
            (names if compared else skipped).add((name, constant))
    return entries, skipped, names


def record_entries(sources):
    entries = []
    for name, text in sources.items():
        code = code_of(text)
        asserted = " ".join(STATIC_ASSERT_RE.findall(code))
        for record, (linux, mapping) in RECORDS.items():
            found = re.search(rf"\bstruct\b[^{{;]*?\b{record}\b[^{{;]*\{{([^}}]*)\}}",
                              code)
            if not found:
                continue
            view = views_of(name)[0]
            fields = FIELD_RE.findall(found.group(1))
            offsets = dict(re.findall(
                rf"offsetof\({record},\s*(\w+)\)\s*==\s*(\d+)", asserted))
            size = re.search(rf"sizeof\({record}\)\s*==\s*(\d+)", asserted)
            unasserted = [field for field in fields if field not in offsets]
            if unasserted or not size:
                raise SystemExit(f"FAIL user-abi-linux: {name}: struct {record} "
                                 "needs a static_assert of its size and of each "
                                 "field's offset; without one: "
                                 f"{', '.join(unasserted) or 'size'}")
            entries.append(Entry(view, f"sizeof({linux})", int(size.group(1)), 64,
                                 f"{name}: sizeof({record}) == {size.group(1)}"))
            for field in fields:
                if field not in mapping:
                    raise SystemExit(f"FAIL user-abi-linux: {name}: struct "
                                     f"{record}'s {field} has no field of {linux} "
                                     "(RECORDS)")
                entries.append(Entry(view, offset(linux, mapping[field]),
                                     int(offsets[field]), 64,
                                     f"{name}: offsetof({record}, {field}) == "
                                     f"{offsets[field]}"))
    return entries


def layout_entries(rows, sources):
    entries, seen = [], set()
    for line in rows:
        abi, row, value = line.split()
        if abi not in VIEW_OF_ABI or row not in LAYOUT:
            raise SystemExit(f"FAIL user-abi-linux: no expression for the row "
                             f"'{line}' (LAYOUT)")
        seen.add((abi, row))
        for view in VIEW_OF_ABI[abi]:
            entries.append(Entry(view, LAYOUT[row], int(value), 64,
                                 f"linux_user/user_abi_linux: {abi} {row} = {value}"))
    missing = [(abi, row) for abi in VIEW_OF_ABI for row in LAYOUT
               if (abi, row) not in seen
               and not (abi != "lp64" and row in LP64_ONLY_ROWS)]
    if missing:
        raise SystemExit(f"FAIL user-abi-linux: rows not printed: {missing}")
    program = sources["linux_user"]
    for name in LAYOUT_FILES:
        for function in re.findall(r"\bfn\s+(user_abi_\w+)", code_of(sources[name])):
            if function not in NOT_A_LINUX_VALUE and function + "(" not in program:
                raise SystemExit(f"FAIL user-abi-linux: {name}: {function} is neither "
                                 "printed by linux_user/user_abi_linux nor named "
                                 "in NOT_A_LINUX_VALUE")
    return entries


def arm64_tree(include):
    """arm64's header directory, or the failure that names what is missing."""
    tree = pathlib.Path(include).resolve()
    missing = [header for header in ARM64_PROBE if not (tree / header).is_file()]
    if missing:
        raise SystemExit(f"FAIL user-abi-linux: no {missing[0]} under {include}: "
                         f"install {ARM64_PACKAGE}, or pass --arm64-include")
    return tree


class Headers:
    """The host C compiler over the installed uapi headers, one view at a time."""

    def __init__(self, scratch, arm64_include):
        self.scratch = pathlib.Path(scratch)
        self.arm64 = arm64_tree(arm64_include)
        multiarch = subprocess.run(["gcc", "-print-multiarch"], check=True,
                                   capture_output=True, text=True).stdout.strip()
        self.system = ["/usr/include", f"/usr/include/{multiarch}"]
        for view, (_, asm) in VIEWS.items():
            directory = self.scratch / view / "asm"
            directory.mkdir(parents=True)
            if asm == "generic":
                for header in GENERIC_ASM:
                    (directory / f"{header}.h").write_text(
                        f"#include <asm-generic/{header}.h>\n")

    def preamble(self, view):
        asm = VIEWS[view][1]
        headers = HEADERS + (GENERIC_HEADERS if asm != "host" else ())
        headers += ARM64_HEADERS if asm == "arm64" else ()
        headers += AMD64_HEADERS if asm == "host" else ()
        lines = [f"#include <{header}>" for header in headers]
        lines.append(f"#define HAS_RESTORER {0 if view == 'riscv32' else 1}")
        return lines

    def compile(self, view, lines, *options):
        source = self.scratch / f"{view}.c"
        source.write_text("\n".join(lines) + "\n")
        flags, asm = VIEWS[view]
        command = ["gcc", *flags, "-nostdinc", "-fdiagnostics-plain-output",
                   "-isystem", str(self.scratch / view)]
        # arm64's tree alone: a header it lacks must not come from the host's.
        for directory in [self.arm64] if asm == "arm64" else self.system:
            command += ["-isystem", str(directory)]
        return source, subprocess.run([*command, *options, str(source)],
                                      capture_output=True, text=True)

    def names(self):
        """(every macro of the host view, the errno names among them)."""
        _, found = self.compile("x86_64", self.preamble("x86_64"), "-dM", "-E")
        if found.returncode:
            raise SystemExit("FAIL user-abi-linux: the Linux headers do not "
                             f"preprocess (linux-libc-dev):\n{found.stderr}")
        macros = set(re.findall(r"^#define (\w+)[ \n]", found.stdout, re.M))
        _, found = self.compile("x86_64", ["#include <linux/errno.h>"], "-dM", "-E")
        errnos = set(re.findall(r"^#define (E[A-Z0-9]+) ", found.stdout, re.M))
        return macros, errnos

    def refused(self, entries):
        """{index: gcc's message} of the entries that the headers refuse."""
        refused = {}
        for view in VIEWS:
            mine = [(i, e) for i, e in enumerate(entries) if e.view == view]
            lines = self.preamble(view)
            at = {}
            for ident, entry in mine:
                lines.append(entry.assertion(ident))
                at[len(lines)] = ident
            source, result = self.compile(view, lines, "-fsyntax-only")
            errors = [line for line in result.stderr.splitlines() if "error:" in line]
            for line in errors:
                number = re.match(rf"{re.escape(str(source))}:(\d+):", line)
                if not number or int(number.group(1)) not in at:
                    raise SystemExit(f"FAIL user-abi-linux: {view} view: {line}")
                refused.setdefault(at[int(number.group(1))],
                                   line.split("error:", 1)[1].strip())
            if result.returncode and not errors:
                raise SystemExit(f"FAIL user-abi-linux: gcc: {result.stderr}")
        return refused


def all_entries(sources, rows, macros, errnos):
    constants, skipped, names = constant_entries(
        {n: t for n, t in sources.items() if n.startswith("kernel/")}, macros, errnos)
    records = record_entries(
        {n: t for n, t in sources.items() if n.startswith("kernel/arch/")})
    layouts = layout_entries(rows, sources)
    return constants, records, layouts, skipped, names


ARM64 = "kernel/arch/arm64/kernel/"
SIGNAL_FRAME_FILE = ARM64 + "signal_frame.tkb"
AMD64 = "kernel/arch/amd64/kernel/"
AMD64_SIGNAL_FRAME_FILE = AMD64 + "signal_frame.tkb"
AMD64_VECTOR_STATE_FILE = AMD64 + "vector_state.tkb"

# (what is planted, file or None for the printed rows, old text, new text)
CONTROLS = (
    ("a wrong flag of neutral code", "kernel/kernel/syscall.tkb",
     "const LINUX_O_CREAT: usize = 0x40;", "const LINUX_O_CREAT: usize = 0x41;"),
    ("a wrong flag of riscv32", "kernel/arch/riscv/kernel/user_abi_current.tkb",
     "const LINUX_O_LARGEFILE: u32 = 0x8000;",
     "const LINUX_O_LARGEFILE: u32 = 0x20000;"),
    ("a wrong errno", "kernel/kernel/syscall.tkb",
     "let LINUX_EBADF: usize = 0 - 9;", "let LINUX_EBADF: usize = 0 - 10;"),
    ("an errno without its sign", "kernel/kernel/syscall.tkb",
     "let LINUX_EBADF: usize = 0 - 9;", "let LINUX_EBADF: usize = 9;"),
    ("a wrong call number", "kernel/kernel/syscall.tkb",
     "const AARCH64_NR_FUTEX: usize = 98;", "const AARCH64_NR_FUTEX: usize = 99;"),
    ("a wrong struct stat offset", LINUX_STAT_FILE,
     "offsetof(LinuxStat, uid) == 24", "offsetof(LinuxStat, uid) == 28"),
    ("a wrong printed layout", None, "lp64 statfs_name_offset 64",
     "lp64 statfs_name_offset 56"),
    # The values that only arm64's headers give. The first two plant
    # asm-generic's O_DIRECTORY and O_LARGEFILE, so a view that read those
    # instead of arm64's would accept them.
    ("asm-generic's O_DIRECTORY for arm64", ARM64 + "pipe_probe.tkb",
     "const O_DIRECTORY: usize = 0x4000;", "const O_DIRECTORY: usize = 0x10000;"),
    ("asm-generic's O_LARGEFILE for arm64", ARM64 + "pipe_probe.tkb",
     "const O_LARGEFILE: usize = 0x20000;", "const O_LARGEFILE: usize = 0x8000;"),
    ("a wrong O_LARGEFILE of arm64's F_GETFL", ARM64 + "user_abi_current.tkb",
     "const LINUX_O_LARGEFILE: u32 = 0x20000;",
     "const LINUX_O_LARGEFILE: u32 = 0x8000;"),
    ("asm-generic's MINSIGSTKSZ for arm64", SIGNAL_FRAME_FILE,
     "const LINUX_MINSIGSTKSZ: usize = 5120;",
     "const LINUX_MINSIGSTKSZ: usize = 2048;"),
    ("arm64's MINSIGSTKSZ for amd64", AMD64_SIGNAL_FRAME_FILE,
     "const LINUX_MINSIGSTKSZ: usize = 2048;",
     "const LINUX_MINSIGSTKSZ: usize = 5120;"),
    ("a wrong uc_flags bit of amd64", AMD64_SIGNAL_FRAME_FILE,
     "const LINUX_UC_STRICT_RESTORE_SS: u64 = 0x4;",
     "const LINUX_UC_STRICT_RESTORE_SS: u64 = 0x8;"),
    ("a wrong second magic word of amd64", AMD64_SIGNAL_FRAME_FILE,
     "const FP_XSTATE_MAGIC2: u32 = 0x46505845;",
     "const FP_XSTATE_MAGIC2: u32 = 0x46505853;"),
    ("a wrong sigcontext offset of amd64", AMD64_SIGNAL_FRAME_FILE,
     "offsetof(Amd64Sigcontext, rdi) == 64",
     "offsetof(Amd64Sigcontext, rdi) == 72"),
    ("a wrong XSAVE header offset of amd64", AMD64_VECTOR_STATE_FILE,
     "offsetof(Amd64XsaveArea, xcomp_bv) == 520",
     "offsetof(Amd64XsaveArea, xcomp_bv) == 528"),
    ("a wrong software byte offset of amd64", AMD64_VECTOR_STATE_FILE,
     "offsetof(Amd64FpSwBytes, xstate_size) == 16",
     "offsetof(Amd64FpSwBytes, xstate_size) == 20"),
    ("a wrong SA_RESTORER", ARM64 + "user_payload.tkb",
     "const SA_RESTORER: usize = 0x04000000;",
     "const SA_RESTORER: usize = 0x08000000;"),
)


def signal_frame_controls(sources):
    """One planted error for each SIGNAL_FRAME and AMD64_SIGNAL_FRAME constant:
    its value plus 1, which no offset of a layout is. A row whose constant the
    frame no longer has gets a control without its text."""
    for file, table in ((SIGNAL_FRAME_FILE, SIGNAL_FRAME),
                        (AMD64_SIGNAL_FRAME_FILE, AMD64_SIGNAL_FRAME)):
        declared = {match.group(1): match.group(0) for match in
                    CONST_RE.finditer(code_of(sources[file]))}
        for constant in table:
            line = declared.get(constant, f"const {constant} is not declared;")
            head, _, value = line.rstrip(";").rpartition("=")
            literal = LITERAL_RE.match(value.strip())
            wrong = (f"{head}= {int(literal.group(1), 0) + 1};" if literal
                     else line)
            yield (f"a wrong {constant} of {file.split('/')[2]}", file,
                   line.strip(), wrong.strip())


def missing_header_controls(scratch):
    """What a tree without arm64's headers must do: fail, and name the package."""
    empty = pathlib.Path(scratch) / "no-arm64-headers"
    (empty / "asm").mkdir(parents=True)
    failures = []
    for what, tree in (("an absent header directory", empty / "absent"),
                       ("a header directory without headers", empty)):
        try:
            arm64_tree(tree)
        except SystemExit as error:
            if ARM64_PACKAGE in str(error):
                continue
        failures.append(f"control not refused: {what}")
    return failures


def planted(sources, rows, macros, errnos, real):
    """(control, the entries that differ from the tree's own); no entries when
    the text to plant in is not in the tree."""
    known = {(e.view, e.what) for e in real}
    for what, name, old, new in (*CONTROLS, *signal_frame_controls(sources)):
        changed, printed = dict(sources), list(rows)
        if old not in (printed if name is None else changed[name]):
            yield what, []
            continue
        if name is None:
            printed[printed.index(old)] = new
        else:
            changed[name] = changed[name].replace(old, new, 1)
        constants, records, layouts, _, _ = all_entries(changed, printed, macros, errnos)
        wrong = [e for e in constants + records + layouts
                 if (e.view, e.what) not in known]
        yield what, wrong


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--arm64-include", default=ARM64_INCLUDE,
                        help="arm64's uapi headers (default: %(default)s)")
    parser.add_argument("program", help="linux_user/user_abi_linux's executable")
    arguments = parser.parse_args()
    run = subprocess.run([arguments.program], capture_output=True, text=True,
                         timeout=10)
    if run.returncode:
        raise SystemExit(f"FAIL user-abi-linux: {arguments.program} exited "
                         f"{run.returncode}")
    rows = run.stdout.splitlines()
    sources = {path.relative_to(ROOT).as_posix(): path.read_text()
               for path in kernel_tree(ROOT)}
    sources = {n: t for n, t in sources.items() if not n.startswith("kernel/tests/")}
    sources["linux_user"] = code_only(
        (ROOT / "linux_user/user_abi_linux/user_abi_linux.tkb").read_text())

    with tempfile.TemporaryDirectory() as scratch:
        headers = Headers(scratch, arguments.arm64_include)
        missing_failures = missing_header_controls(scratch)
        macros, errnos = headers.names()
        constants, records, layouts, skipped, names = all_entries(
            sources, rows, macros, errnos)
        real = constants + records + layouts
        controls = list(planted(sources, rows, macros, errnos, real))
        entries = real + [e for _, wrong in controls for e in wrong]
        refused = headers.refused(entries)

    failures = list(missing_failures)
    for i in sorted(i for i in refused if i < len(real)):
        said = refused[i]
        if said.startswith("static assertion failed"):
            said = f"another value for {entries[i].expression}"
        failures.append(f"{entries[i].what}: the {entries[i].view} headers give {said}")
    for extra in sorted(skipped):
        failures.append(f"{extra[0]}: {extra[1]} has no header view that can "
                        "compare it (ABSENT)")
    # After the tree's own numbers: a wrong one there also leaves a control
    # without its text, and that must not be the message.
    at = len(real)
    for what, wrong in controls:
        if not wrong:
            failures.append(f"control '{what}': its text is not in the tree (CONTROLS)")
        elif not all(at + i in refused for i in range(len(wrong))):
            failures.append(f"control not refused: {what}")
        at += len(wrong)
    if failures:
        for failure in failures:
            print(f"FAIL user-abi-linux: {failure}", file=sys.stderr)
        return 1
    report_pass("user-abi-linux",
                f"{len(names)} constants, {len(records)} record numbers and "
                f"{len(rows)} layout rows are Linux's by the installed headers; "
                f"{len(controls)} planted errors and missing arm64 headers refused",
                constants=len(names), records=len(records), layouts=len(layouts),
                controls=len(controls))
    return 0


if __name__ == "__main__":
    sys.exit(main())
