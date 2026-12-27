#!/usr/bin/env python3
"""Dispatcher argument bindings follow Linux's aarch64 argument order.

GitHub issue #1904 (prevention for #1893): the setsockopt arm of
`kernel_syscall_dispatch_action` read optname (x2) as optval and optval (x3)
as optlen. Nothing compared the arm's register choice with Linux's argument
order, so the shift passed every build and failed only a real call.

The rule, over every top-level `if (... number == N ...) {` arm of the
dispatch function (kernel/kernel/syscall.tkb):

1. Declared in one place. An arm reads its argument registers only in
   binding lines `let <name>: <type> = x<k>;`. A bound arm that also reads a
   raw `x0`..`x5` elsewhere (its condition included) is refused, so the
   bindings are the arm's only register extraction.
2. Linux's name for Linux's slot. `<name>` must be the k-th argument of
   every syscall the arm serves, as kernel/LINUX_SYSCALL_ARGS.tsv records it
   (generated from Linux's headers by scripts/gen_linux_syscall_args.py,
   with a source line per row). In an arm serving several syscalls a slot
   only some of them have (accept4's flags) is compared with those. #1893's `let optval: usize = x2;` is refused
   because setsockopt's x2 is `optname`.
3. Ratchet. Arms not yet converted to bindings are listed in UNBOUND_ARMS
   with their raw reads; a listed arm that gained bindings or lost its raw
   reads is stale and refused, and an unlisted arm with raw reads is
   refused, so the list only shrinks.

4. Handlers that take the call whole (GitHub issue #2707). A function of
   HANDLERS reads its arguments from the record in binding lines
   `let <name>: <type> = call.arg<k>;`, every argument of its syscall once,
   under Linux's name for the slot.

Strength: the check is lexical over the dispatch function and the handlers of
HANDLERS. It does not see a
register passed through a helper's parameter (the helper's own name for it is
not compared), nor the prologue before the first arm; see the #1904 audit.

Controls: scripts/check_syscall_argument_order_controls.py.
"""

import pathlib
import re
import sys

from check_guest_syscalls_dispatched import (NUM, SYSCALL_TKB, consts,
                                             dispatch_body, to_int)
from pass_line import report_pass
from source_scan import code_only

ROOT = pathlib.Path(__file__).resolve().parent.parent
TABLE = "kernel/LINUX_SYSCALL_ARGS.tsv"

ARM_RE = re.compile(r"\bif\s*\((?P<cond>[^{;]*?\bnumber\s*==[^{;]*?)\)\s*\{")
NUMBER_RE = re.compile(r"\bnumber\s*==\s*([A-Za-z_0-9]+)\b")
BIND_RE = re.compile(r"\blet\s+(\w+)\s*:\s*\w+\s*=\s*x([0-5])\s*;")
RAW_RE = re.compile(r"\bx[0-5]\b")
# A Linux argument name that is a Takibi hard keyword is bound with a
# trailing underscore (socket's `type` as `type_`).
KEYWORDS = {"type"}

CALL_BIND_RE = re.compile(r"\blet\s+(\w+)\s*:\s*\w+\s*=\s*call\.arg([0-5])\s*;")
# Handler -> the syscall whose arguments it binds from the call record.
HANDLERS = {"syscall_pselect": "pselect6"}

# Arm (syscall names joined by "/") -> reviewed reason it still reads raw
# registers. Shrink only: convert an arm to bindings and delete its row.
# Every row is pre-#1904 code; #1925 converts them.
UNBOUND_ARMS: dict = {
    "accept/accept4": "#1925",
    "bind": "#1925",
    "brk": "#1925",
    "chdir": "#1925",
    "close": "#1925",
    "epoll_ctl/faccessat/faccessat2": "#1925",
    "execve/execveat": "#1925",
    "exit/exit_group": "#1925",
    "fstatat": "#1925",
    "getcpu": "#1925",
    "getcwd": "#1925",
    "getdents64": "#1925",
    "getitimer": "#1925",
    "getrusage": "#1925",
    "getsid": "#1925",
    "getuid/geteuid/getgid/getegid/setregid/setgid/setreuid/setuid/setresuid/getresuid/setresgid/getresgid/getgroups/setgroups": "#1925",
    "ioctl": "#1925",
    "kill": "#1925",
    "listen": "#1925",
    "lseek": "#1925",
    "madvise": "#1925",
    "mkdirat/unlinkat/renameat/truncate/ftruncate": "#1925",
    "mprotect": "#1925",
    "munmap": "#1925",
    "nanosleep": "#1925",
    "openat": "#1925",
    "pipe2": "#1925",
    "ppoll": "#1925",
    "prlimit64": "#1925",
    "read": "#1925",
    "readv": "#1925",
    "reboot": "#1925",
    "rt_sigprocmask": "#1925",
    "rt_sigsuspend": "#1925",
    "sched_getaffinity": "#1925",
    "sched_setaffinity": "#1925",
    "sendfile": "#1925",
    "sendto": "#1925",
    "setitimer": "#1925",
    "sigaltstack": "#1925",
    "statfs": "#1925",
    "sysinfo": "#1925",
    "syslog": "#1925",
    "umask": "#1925",
    "uname": "#1925",
    "write": "#1925",
    "writev": "#1925",
}


def linux_table(text: str) -> dict:
    out = {}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        number, name, _entry, args, _source = line.split("\t")
        out[int(number)] = (name, [] if args == "-" else args.split(","))
    return out


def arms(body: str, table: dict):
    """(start, condition, numbers, arm text) per top-level number arm."""
    out = []
    depth_at = []
    depth = 0
    for ch in body:
        depth_at.append(depth)
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
    for m in ARM_RE.finditer(body):
        # A top-level statement of the function body, found by brace depth
        # rather than indentation (#1311: checks must not read layout).
        if depth_at[m.start()] != 1:
            continue
        depth = 0
        end = len(body)
        for i in range(m.end() - 1, len(body)):
            if body[i] == "{":
                depth += 1
            elif body[i] == "}":
                depth -= 1
                if depth == 0:
                    end = i + 1
                    break
        numbers = []
        for arg in NUMBER_RE.findall(m.group("cond")):
            if re.fullmatch(NUM, arg):
                numbers.append(to_int(arg))
            elif arg in table:
                numbers.append(table[arg])
        out.append((m.start(), m.group("cond"), numbers, body[m.start():end]))
    return out


def function_body(text: str, name: str) -> str:
    start = re.search(rf"\bfn\s+{name}\(", text)
    if start is None:
        return ""
    end = re.search(r"\n}\n", text[start.end():])
    return text[start.end():start.end() + end.end()] if end else ""


def handler_problems(text: str, linux: dict) -> list:
    found = []
    for handler, syscall in HANDLERS.items():
        args = next((a for name, a in linux.values() if name == syscall), [])
        bound = [(name, int(slot)) for name, slot
                 in CALL_BIND_RE.findall(function_body(text, handler))]
        want = [(name + "_" if name in KEYWORDS else name, slot)
                for slot, name in enumerate(args)]
        if not want or sorted(bound, key=lambda b: b[1]) != want:
            found.append(f"{SYSCALL_TKB}: {handler} binds {bound} from the call, "
                         f"but {syscall}'s arguments are {want} ({TABLE})")
    return found


def problems(sources: dict, unbound: dict = None) -> list:
    unbound = UNBOUND_ARMS if unbound is None else unbound
    text = code_only(sources[SYSCALL_TKB])
    body = dispatch_body(text)
    if not body:
        return [f"{SYSCALL_TKB}: no dispatch function body found"]
    linux = linux_table(sources[TABLE])
    found = handler_problems(text, linux)
    seen = set()
    for _start, cond, numbers, arm in arms(body, consts(text)):
        if not numbers:
            continue
        missing = [n for n in numbers if n not in linux]
        if missing:
            # Takibi-private numbers have no Linux row and no Linux order.
            continue
        key = "/".join(dict.fromkeys(linux[n][0] for n in numbers))
        bindings = BIND_RE.findall(arm)
        raw = len(RAW_RE.findall(arm)) - len(bindings)
        for name, slot in bindings:
            served = [n for n in numbers if int(slot) < len(linux[n][1])] or numbers
            for n in served:
                lname, args = linux[n]
                want = args[int(slot)] if int(slot) < len(args) else None
                if want in KEYWORDS:
                    want += "_"
                if name != want:
                    found.append(f"{SYSCALL_TKB}: arm `{cond.strip()}` binds `{name}` "
                                 f"to x{slot}, but {lname}'s x{slot} is "
                                 f"`{want}` ({TABLE})")
        if bindings and raw:
            found.append(f"{SYSCALL_TKB}: arm {key} declares bindings but also reads "
                         f"{raw} raw argument register(s); extract every argument "
                         "in its binding lines")
        if not bindings and raw:
            seen.add(key)
            if key not in unbound:
                found.append(f"{SYSCALL_TKB}: arm {key} reads {raw} raw argument "
                             "register(s); bind them as `let <linux name>: usize = "
                             "x<k>;` at the arm's start")
    for key in sorted(set(unbound) - seen):
        found.append(f"UNBOUND_ARMS lists {key}, which no longer reads raw "
                     "registers without bindings; delete the row")
    return found


def sources_on_disk() -> dict:
    return {path: (ROOT / path).read_text() for path in (SYSCALL_TKB, TABLE)}


def main() -> int:
    sources = sources_on_disk()
    found = problems(sources)
    for line in found:
        print(line)
    if found:
        return 1
    bindings = len(BIND_RE.findall(dispatch_body(code_only(sources[SYSCALL_TKB]))))
    report_pass("syscall-argument-order",
                "dispatcher argument bindings follow Linux's argument order",
                bindings=bindings, linux_rows=len(linux_table(sources[TABLE])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
