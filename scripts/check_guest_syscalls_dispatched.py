#!/usr/bin/env python3
"""Every syscall number an in-tree guest program issues is dispatched.

GitHub issue #792 (follow-up of #665). /bin/protocol-trace issued sched_yield
(124) only on a load-dependent path, and the kernel had no arm for 124: the
call fell through to ENOSYS and the unimplemented_syscalls view saw it only
when that path ran, which surfaced as an intermittent DDB stall.

The rule: every syscall number an in-tree EL0 program can issue has an arm in
`kernel_syscall_dispatch_action` (kernel/kernel/syscall.tkb), or is listed in
EXPECTED_ENOSYS below with the reason the guest wants ENOSYS. A listed number
that no guest issues, or that the kernel now dispatches, is stale and refused.

Guest forms collected (lexical, comments stripped):
- `.tkb`: the first argument of every `svcN(...)` call, a decimal or hex
  literal or a `const NAME: usize = N;` of the same file, plus every
  `const *_SYSCALL: usize = N;` whether or not it is used. A first argument
  that is neither is refused, so a new form cannot slip past. A wrapper named
  `svcN_NAME(number: usize, ...)` may forward its own `number`; its calls are
  read in the same way as those of `svcN`.
  An `el0_*.tkb` file holds one `svc5` call (D5325: a rewritten wrapper that
  called itself compiled).
- `.S` and `.c` under kernel/: `mov x8, #N` immediately before `svc #0`, and
  in a C file that contains `svc #0`, `call(N, ...)` of its raw-ABI wrapper.
Kernel side: `number == N` and `number == NAME` inside the dispatch function,
or in a function `syscall_is_NAME(number: usize)` that it asks,
NAME resolved against syscall.tkb's own constants, and the arms of a
`match number {`, which must be numbers or `_`.

GitHub issue #1726: Takibi's private calls are numbered once, in
kernel/lib/private_syscall.tkb (TAKIBI_NR_*, from 0x0100_0000), and the
dispatch serves the whole range through `takibi_private_syscall(number)`. A
guest may name a TAKIBI_NR_ constant directly or through a const of its own
file. The former private numbers 451-453 are Linux's (cachestat, fchmodat2,
map_shadow_stack) and answer ENOSYS: a guest that still issues one is
refused, so a missed swap to the shared constant cannot pass as an ordinary
unimplemented call.

GitHub issue #2516: the numbers that riscv32 programs may use are the table of
kernel/lib/syscall_number_rv32.tkb. Every canonical number there must have an
arm too, whether or not a guest here issues it: the table says that the call is
served. RV32_UNSERVED lists the reviewed exceptions, and refuses a stale one.

GitHub issue #2585: the other way round, every Linux number that the dispatcher
matches is a canonical number of that table, or is in RV32_ABSENT with the
reason why riscv32 answers ENOSYS. So a call that is added for arm64 is not
forgotten there. The check does not know whether the layouts fit, and it does
not see commands inside a call (fcntl's, ioctl's).

Controls: scripts/check_guest_syscalls_dispatched_controls.py.
"""

import pathlib
import re
import sys

from check_lock_rank_wrappers import functions
from pass_line import report_pass
from source_scan import code_only, function_header, kernel_tree, per_file

ROOT = pathlib.Path(__file__).resolve().parent.parent
KERNEL = ROOT / "kernel"
SYSCALL_TKB = "kernel/kernel/syscall.tkb"
DISPATCH_FN = "kernel_syscall_dispatch_action"

# syscall number -> why a guest issues it and expects ENOSYS. Reviewed only.
EXPECTED_ENOSYS: dict = {
    58: "vhangup: /lib/syscall-unlisted checks that it does not fork (#1725)",
    107: "timer_create: the same",
    435: "clone3: the same; a C library then asks clone",
}

NUM = r"(0x[0-9A-Fa-f_]+|[0-9][0-9_]*)"
CONST_RE = re.compile(r"\bconst\s+([A-Z_][A-Z_0-9]*)\s*:\s*u(?:size|64)\s*=\s*" + NUM + r"\s*;")
SVC_RE = re.compile(r"\bsvc[0-9]+(?:_\w+)?\(\s*([^,()]+?)\s*,")
# A wrapper's header up to and with the call that forwards its number.
FORWARD_RE = re.compile(r"\bfn\s+svc[0-9]+_\w+\(\s*number\s*:\s*usize\s*,"
                        r"(?:(?!\n\}).)*?\bsvc[0-9]+\(\s*number\s*,", re.S)
WRAPPER_FILE_RE = re.compile(r"/el0_\w+\.tkb$")
ASM_RE = re.compile(r"mov\s+x8\s*,\s*#?" + NUM + r"\s*(?:\\n\s*)?(?:\n\s*)?svc\s+#0")
C_CALL_RE = re.compile(r"\bcall\(\s*" + NUM + r"\s*,")
DISPATCH_HEADER_RE = function_header(DISPATCH_FN + r"\b")
ASKED_RE = re.compile(r"\bif \((syscall_is_\w+)\(number\)\)")
DISPATCH_RE = re.compile(r"\bnumber\s*==\s*([A-Za-z_0-9]+)\b")
# A `match number {` with its indentation, up to the brace in the same column.
MATCH_RE = re.compile(r"^( *)[^\n]*\bmatch\s+number\s*\{\n(.*?)^\1\}", re.S | re.M)
ARM_RE = re.compile(r"^( *)([^\n]+?)\s*=>", re.M)


PRIVATE_TKB = "kernel/lib/private_syscall.tkb"
PRIVATE_FROM = 0x0100_0000
PRIVATE_CALL = "takibi_private_syscall(number)"
FORMER_PRIVATE = {451: "cachestat", 452: "fchmodat2", 453: "map_shadow_stack"}
ALIAS_RE = re.compile(r"\bconst\s+([A-Z_][A-Z_0-9]*)\s*:\s*usize\s*=\s*(TAKIBI_NR_[A-Z_0-9]+)\s*;")


def private_table() -> dict:
    text = (ROOT / PRIVATE_TKB).read_text()
    return {name: value for name, value in consts(code_only(text)).items()
            if name.startswith("TAKIBI_NR_")}


def to_int(text: str) -> int:
    return int(text.replace("_", ""), 0)


def strip_tkb_comments(text: str) -> str:
    """source_scan's lexer (GitHub issue #818): block comments too."""
    return code_only(text)


def strip_c_comments(text: str) -> str:
    """C shares Takibi's comment and literal syntax for this purpose."""
    return code_only(text)


def kernel_sources() -> dict:
    out = {}
    for path in kernel_tree(KERNEL.parent, "*"):
        if path.suffix in (".tkb", ".S", ".c") and path.is_file():
            out[str(path.relative_to(ROOT))] = path.read_text(encoding="utf-8")
    return out


def consts(text: str) -> dict:
    return {m.group(1): to_int(m.group(2)) for m in CONST_RE.finditer(text)}


@per_file
def file_guest_numbers(path: str, raw: str):
    """((number, where), ...) and problems of one guest-issuing file. Cached
    by content (#808): each control changes one file, so the others are
    scanned once for the whole control set."""
    issued = []
    problems = []
    if path == SYSCALL_TKB:
        return (), ()
    if WRAPPER_FILE_RE.search(path):
        # Before the skip below: a wrapper that lost its call names no svc.
        calls = len(re.findall(r"\bsvc5\(", strip_tkb_comments(raw)))
        if calls != 1:
            problems.append(f"{path}: a wrapper file holds one svc5 call, found {calls}: "
                            "the wrapper calls itself or nothing, or needs its own file")
    if path.endswith(".tkb"):
        if "svc" not in raw and "_SYSCALL" not in raw:
            # Neither collected form can occur; skip the lexer (CPU budget).
            return (), tuple(problems)
        text = strip_tkb_comments(raw)
        table = consts(text)
        shared = private_table()
        table.update({name: shared[target] for name, target in ALIAS_RE.findall(text)
                      if target in shared})
        for name, value in shared.items():
            if name in text and name not in table:
                table[name] = value
        for name, value in table.items():
            if name.endswith("_SYSCALL"):
                issued.append((value, f"{path}:{name}"))
        # Same length and lines, so that a reported line stays right.
        calls = FORWARD_RE.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), text)
        for m in SVC_RE.finditer(calls):
            arg = m.group(1)
            if re.fullmatch(NUM, arg):
                issued.append((to_int(arg), f"{path}:svc({arg})"))
            elif arg in table:
                issued.append((table[arg], f"{path}:svc({arg})"))
            else:
                line = text.count("\n", 0, m.start()) + 1
                problems.append(f"{path}:{line}: svc number `{arg}` is not a literal "
                                "or a const of this file; the check cannot read it")
    else:
        text = strip_c_comments(raw)
        if not re.search(r"svc\s+#0", text):
            return (), ()
        for m in ASM_RE.finditer(text):
            issued.append((to_int(m.group(1)), f"{path}:mov x8,#{m.group(1)}"))
        if path.endswith(".c"):
            for m in C_CALL_RE.finditer(text):
                issued.append((to_int(m.group(1)), f"{path}:call({m.group(1)})"))
    return tuple(issued), tuple(problems)


def guest_numbers(sources: dict):
    """(number -> [where], problems) over every guest-issuing source."""
    issued: dict = {}
    problems = []
    for path, raw in sources.items():
        file_issued, file_problems = file_guest_numbers(path, raw)
        for number, where in file_issued:
            issued.setdefault(number, []).append(where)
        problems.extend(file_problems)
    return issued, problems


def dispatch_body(text: str) -> str:
    """The dispatch function's body, found as check_lock_rank_wrappers finds
    one: an effect row's or refinement's `{` is not the body.

    The parse starts at each `fn kernel_syscall_dispatch_action` header
    rather than at the top of syscall.tkb: walking every function before it
    was most of this check's CPU and pushed its controls over the 2000 ms
    langcheck member budget under a loaded allcheck (land of 952483798)."""
    for header in DISPATCH_HEADER_RE.finditer(text):
        for name, _header, body in functions(text[header.start():]):
            if name == DISPATCH_FN:
                return body
            break
    return ""


def dispatched_numbers(sources: dict):
    numbers, problems = dispatched_scan(sources[SYSCALL_TKB])
    return set(numbers), list(problems)


@per_file
def dispatched_scan(raw: str):
    """The dispatched numbers and problems of syscall.tkb's text, cached by
    content (#808): most controls leave syscall.tkb unchanged."""
    numbers, problems = dispatched_uncached(raw)
    return frozenset(numbers), tuple(problems)


def dispatched_uncached(raw: str):
    text = strip_tkb_comments(raw)
    table = consts(text)
    body = dispatch_body(text)
    numbers = set()
    problems = []
    if not body:
        return numbers, [f"{SYSCALL_TKB}: no `fn {DISPATCH_FN}` body found"]
    if PRIVATE_CALL in body:
        shared = private_table()
        base = shared.get("TAKIBI_NR_PRIVATE_BASE")
        count = shared.get("TAKIBI_NR_PRIVATE_COUNT")
        if base is not None and count is not None:
            numbers.update(range(base, base + count))
    # `if (syscall_is_statx(number))`: the comparison is in that function.
    arms = body
    for name in sorted(set(ASKED_RE.findall(body))):
        asked = re.search(r"\bfn " + name + r"\(number: usize\) -> bool \{(.*?)\n\}",
                          text, re.S)
        if asked is None:
            problems.append(f"{SYSCALL_TKB}: no `fn {name}(number: usize) -> bool` found")
        else:
            arms += asked.group(1)
    names = [m.group(1) for m in DISPATCH_RE.finditer(arms)]
    for m in MATCH_RE.finditer(arms):
        found = ARM_RE.findall(m.group(2))
        # The arms of this match stand in the column of its first one.
        names += [name.strip() for column, arm in found if column == found[0][0]
                  for name in arm.split("|") if name.strip() != "_"]
    if len(re.findall(r"\bmatch\s+number\b", arms)) != len(MATCH_RE.findall(arms)):
        problems.append(f"{SYSCALL_TKB}: a `match number` that the check cannot read")
    for arg in names:
        if re.fullmatch(NUM, arg):
            numbers.add(to_int(arg))
        elif arg in table:
            numbers.add(table[arg])
        else:
            problems.append(f"{SYSCALL_TKB}: dispatch compares number with `{arg}`, "
                            "not a literal or a const of the file")
    return numbers, problems


# canonical number -> why the rv32 table lists it before the kernel answers it.
RV32_UNSERVED: dict = {}

# canonical number -> why the kernel answers it on arm64 and not on riscv32. The
# names are Linux's; asm/unistd_32.h has none of those that "rv32 Linux lacks".
# Not seen by the check, and so noted here by hand: fcntl64 (25) has a row, but
# its lock commands F_GETLK64, F_SETLK64 and F_SETLKW64 (12 to 14) answer ENOSYS
# on riscv32, and so do 5 to 7, F_GETLK to F_SETLKW, which arm64 serves with
# another struct flock (#2585).
RV32_ABSENT: dict = {
    5: "setxattr: the riscv32 root is read only, and no program has tried it (#2585)",
    6: "lsetxattr: as setxattr (#2585)",
    7: "fsetxattr: as setxattr (#2585)",
    8: "getxattr: no program has tried it on riscv32 (#2585)",
    9: "lgetxattr: as getxattr (#2585)",
    10: "fgetxattr: as getxattr (#2585)",
    11: "listxattr: as getxattr (#2585)",
    12: "llistxattr: as getxattr (#2585)",
    13: "flistxattr: as getxattr (#2585)",
    14: "removexattr: as setxattr (#2585)",
    15: "lremovexattr: as setxattr (#2585)",
    16: "fremovexattr: as setxattr (#2585)",
    38: "renameat: rv32 Linux lacks it; its libcs call renameat2 (276)",
    52: "fchmod: the riscv32 root is read only, and no program has tried it (#2585)",
    53: "fchmodat: as fchmod (#2585)",
    54: "fchownat: as fchmod (#2585)",
    55: "fchown: as fchmod (#2585)",
    67: "pread64: the arm takes the position's two words; no program has tried it (#2585)",
    68: "pwrite64: as pread64 (#2585)",
    76: "splice: the riscv32 root is read only, and no program has tried it (#2585)",
    79: "newfstatat: rv32 Linux lacks it; its libcs call statx (291)",
    80: "fstat: rv32 Linux lacks it; its libcs call statx (291)",
    82: "fsync: the riscv32 root is read only, and no program has tried it (#2585)",
    83: "fdatasync: as fsync (#2585)",
    88: "utimensat: rv32 Linux lacks it; utimensat_time64 (412) needs a row and a trial (#2585)",
    101: "nanosleep: rv32 Linux lacks it; its libcs call clock_nanosleep_time64 (407)",
    260: "wait4: rv32 Linux lacks it; its libcs call waitid (95)",
    285: "copy_file_range: as splice (#2585)",
}

RV32_TKB = "kernel/lib/syscall_number_rv32.tkb"
RV32_TABLE_RE = re.compile(r"\bSYSCALL_RV32_TABLE\s*:\s*\[u16;\s*([0-9]+)\]\s*=\s*\{([^}]*)\}")


def rv32_table(sources: dict):
    """The (rv32, canonical) rows of the riscv32 table, or None when the check
    cannot read as many numbers as the table declares."""
    found = RV32_TABLE_RE.findall(code_only(sources[RV32_TKB]))
    if len(found) != 1:
        return None
    cells = [cell.strip() for cell in found[0][1].split(",") if cell.strip()]
    if len(cells) != int(found[0][0]) or len(cells) % 2 or not all(
            re.fullmatch(NUM, cell) for cell in cells):
        return None
    numbers = [to_int(cell) for cell in cells]
    return list(zip(numbers[::2], numbers[1::2]))


def problems(sources: dict, expected: dict = None):
    expected = EXPECTED_ENOSYS if expected is None else expected
    issued, found = guest_numbers(sources)
    dispatched, more = dispatched_numbers(sources)
    found += more
    for number in sorted(issued):
        if number in FORMER_PRIVATE:
            sites = sorted(set(issued[number]))
            found.append(f"syscall {number} is issued by {', '.join(sites)}: it is "
                         f"Linux's {FORMER_PRIVATE[number]} and answers ENOSYS since "
                         f"#1726; name {PRIVATE_TKB}'s TAKIBI_NR_ constant instead")
            continue
        if number not in dispatched and number not in expected:
            sites = sorted(set(issued[number]))
            found.append(f"syscall {number} is issued by {', '.join(sites)} "
                         f"but {SYSCALL_TKB} has no `number == {number}` arm in "
                         f"{DISPATCH_FN} (implement it, or list it in EXPECTED_ENOSYS "
                         "with the reason)")
    rows = rv32_table(sources)
    if not rows:
        found.append(f"{RV32_TKB}: SYSCALL_RV32_TABLE is not one list of as many "
                     "numbers as it declares; the check cannot read it")
    for number in sorted(RV32_UNSERVED):
        if number in dispatched or number not in {row[1] for row in rows or []}:
            found.append(f"RV32_UNSERVED lists {number}, which the kernel dispatches or "
                         f"{RV32_TKB} does not list: stale, remove it")
    served = {row[1] for row in rows or []}
    linux = {number for number in dispatched if number < PRIVATE_FROM}
    for number in sorted(linux - served - set(RV32_ABSENT)) if rows else []:
        found.append(f"{SYSCALL_TKB} answers syscall {number}, but {RV32_TKB} has no row "
                     "for it: add the row when the handler reads and writes rv32's "
                     "layouts, or list the number in RV32_ABSENT with the reason")
    for number in sorted(RV32_ABSENT):
        if number not in dispatched or number in served:
            found.append(f"RV32_ABSENT lists {number}, which the kernel does not dispatch or "
                         f"{RV32_TKB} lists: stale, remove it")
    for raw, canonical in rows or []:
        if canonical not in dispatched and canonical not in RV32_UNSERVED:
            found.append(f"{RV32_TKB} maps the rv32 syscall {raw} to {canonical}, "
                         f"but {SYSCALL_TKB} has no `number == {canonical}` arm in "
                         f"{DISPATCH_FN}: a program gets ENOSYS for a listed call")
    for number in sorted(expected):
        if number in dispatched:
            found.append(f"EXPECTED_ENOSYS lists {number}, but the kernel dispatches it: stale")
        elif number not in issued:
            found.append(f"EXPECTED_ENOSYS lists {number}, but no guest issues it: stale")
    return found


def main() -> int:
    sources = kernel_sources()
    found = problems(sources)
    if found:
        for line in found:
            print(f"guest-syscalls-dispatched: {line}", file=sys.stderr)
        return 1
    issued, _ = guest_numbers(sources)
    dispatched, _ = dispatched_numbers(sources)
    files = {where.split(":")[0] for sites in issued.values() for where in sites}
    report_pass("guest-syscalls-dispatched",
                f"{len(issued)} guest syscall numbers from {len(files)} files, "
                f"and {len(rv32_table(sources))} rows of the rv32 table, "
                f"all among {len(dispatched)} dispatched but {len(RV32_UNSERVED)} "
                "reviewed exception; the table has every dispatched Linux number but "
                f"{len(RV32_ABSENT)} with a reason",
                numbers=len(issued), files=len(files), dispatched=len(dispatched))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
