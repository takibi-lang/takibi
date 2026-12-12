#!/usr/bin/env python3
"""Linked-image check of the riscv32 sret path and assembly entries (#1676).

Usage:
  buildcheck_riscv32_asm_invariants.py KERNEL_ELF --takibi-object OBJ
      --asm-entries "NAME ..." --trap-entry NAME ASM_OBJ ...
  buildcheck_riscv32_asm_invariants.py --controls

kernel/arch/riscv/AGENTS.md's sret rule, checked on the disassembled image
rather than on the compiler's text (test/test_takibi.ml pins that) or by
booting (riscv32-kernel-qemu): for every sret,

  1. the return interval starts at the last `csrw sepc` before the sret in
     the same symbol; inside it only loads, ALU on temporaries, forward
     branches inside the interval and csrw of sepc, sstatus and sscratch
     may appear, and after the last csrw only loads;
  2. sp is written exactly once in the interval, by the load just before
     the sret;
  3. sstatus.SIE is clear on entry to the interval: either a `csrci
     sstatus` with bit 1 precedes it in the symbol, or the symbol is the
     trap entry (the hart cleared SIE on the trap) and no function its
     calls reach writes sstatus (no csrs/csrsi/csrw sstatus, no indirect
     call the check cannot follow).

The hart's kernel tp (#1675): the trap entry reloads tp with exactly one
`lw tp, K(sp)` before it calls dispatch (a trap from U arrives with the
user's tp), and every sret symbol stores it with `sw tp, K(sp)` after its
dispatch call (if any) and before its return interval, with the same K: the frame's compiler-generated
kernel_tp offset.

Assembly is a leaf (#1133): each assembly object enters Takibi only at a
declared entry, as for arm64 (asm_takibi_entry_problems is shared).
"""

import re
import subprocess
import sys

from buildcheck_kernel_asm_invariants import asm_takibi_entry_problems, nm_symbols
from pass_line import report_pass

LLVM_OBJDUMP = "llvm-objdump-20"
SYMBOL_RE = re.compile(r"^([0-9a-f]+) <([^>]+)>:$")
INSN_RE = re.compile(r"^\s*([0-9a-f]+):\s+(.*)$")
TARGET_RE = re.compile(r"<([A-Za-z_.$][\w.$]*)(\+0x[0-9a-f]+)?>")
LOADS = {"lw", "lh", "lhu", "lb", "lbu"}
ALU = {"andi", "addi", "mv", "li", "ori", "xori", "slli", "srli", "and", "or"}
BRANCHES = {"bnez", "beqz", "beq", "bne", "blt", "bge", "bltu", "bgeu"}
CALLS = {"jal", "jalr", "j", "tail", "call", "jr"}
RETURN_CSRS = {"sepc", "sstatus", "sscratch"}
SIE_BIT = 0x2


def disassemble(elf):
    out = subprocess.run([LLVM_OBJDUMP, "-d", "--no-show-raw-insn", elf],
                         check=True, capture_output=True, text=True).stdout
    return parse(out.splitlines())


def parse(lines):
    """[(address, mnemonic, operands, symbol)] in text order."""
    insns = []
    symbol = "?"
    for line in lines:
        m = SYMBOL_RE.match(line)
        if m:
            symbol = m.group(2)
            continue
        m = INSN_RE.match(line)
        if not m:
            continue
        parts = m.group(2).strip().split(None, 1)
        if not parts:
            continue
        insns.append((int(m.group(1), 16), parts[0],
                      parts[1].strip() if len(parts) > 1 else "", symbol))
    return insns


def operands(text):
    return [o.strip() for o in text.split("<")[0].split(",") if o.strip()]


def dest(mnemonic, ops):
    if mnemonic in LOADS or mnemonic in ALU or mnemonic in ("csrr", "csrrw",
                                                           "csrrs", "csrrc"):
        return ops[0] if ops else None
    return None


def writes_sstatus(mnemonic, ops):
    if mnemonic in ("csrw", "csrs", "csrsi", "csrwi") and ops and ops[0] == "sstatus":
        return True
    if mnemonic in ("csrrw", "csrrs", "csrrwi", "csrrsi") and len(ops) > 1 \
            and ops[1] == "sstatus":
        return True
    return False


def clears_sie(mnemonic, ops):
    if mnemonic != "csrci" or len(ops) != 2 or ops[0] != "sstatus":
        return False
    try:
        return int(ops[1], 0) & SIE_BIT != 0
    except ValueError:
        return False


def branch_target(ops_text):
    m = re.search(r"\b0x([0-9a-f]+)\b", ops_text.split("<")[0])
    return int(m.group(1), 16) if m else None


def call_graph(insns):
    """symbol -> (called symbols, has an indirect call or jump)."""
    graph = {}
    for _, mn, ops_text, sym in insns:
        callees, indirect = graph.setdefault(sym, (set(), [False]))
        if mn not in CALLS:
            continue
        m = TARGET_RE.search(ops_text)
        if m:
            if m.group(1) != sym:
                callees.add(m.group(1))
        elif mn == "jalr" and ops_text.strip() != "zero, 0x0(ra)":
            # A linking jump through a register: a function pointer call.
            # `jr reg` without a link is LLVM's switch jump table, which
            # stays inside the function.
            indirect[0] = True
    return graph


def reach(graph, start):
    seen, todo = set(), [start]
    while todo:
        s = todo.pop()
        if s in seen:
            continue
        seen.add(s)
        todo.extend(graph.get(s, (set(), [False]))[0])
    return seen


def sret_problems(insns, trap_entry):
    problems = []
    graph = call_graph(insns)
    srets = 0
    for i, (addr, mn, _, sym) in enumerate(insns):
        if mn != "sret":
            continue
        srets += 1
        where = "sret at %#x in %s" % (addr, sym)
        body = [j for j in range(i) if insns[j][3] == sym]
        sepc = [j for j in body if insns[j][1] == "csrw"
                and operands(insns[j][2])[:1] == ["sepc"]]
        if not sepc:
            problems.append("%s: no csrw sepc before it in the symbol" % where)
            continue
        start = sepc[-1]
        interval = insns[start:i]
        end_addr = addr
        last_csrw = max(k for k, x in enumerate(interval) if x[1] == "csrw")
        sp_writes = 0
        for k, (a, m2, ops_text, _) in enumerate(interval):
            ops = operands(ops_text)
            if m2 == "csrw":
                if ops[:1] and ops[0] not in RETURN_CSRS:
                    problems.append("%s: csrw %s at %#x in the return interval"
                                    % (where, ops[0], a))
            elif m2 in LOADS:
                pass
            elif k > last_csrw:
                problems.append("%s: %s at %#x after the last csrw; only loads "
                                "may follow it" % (where, m2, a))
            elif m2 in ALU:
                pass
            elif m2 in BRANCHES:
                t = branch_target(ops_text)
                if t is None or not (a < t <= end_addr):
                    problems.append("%s: branch at %#x leaves the return "
                                    "interval" % (where, a))
            else:
                problems.append("%s: %s at %#x in the return interval"
                                % (where, m2, a))
            if dest(m2, ops) == "sp":
                sp_writes += 1
        last = interval[-1] if interval else None
        if not last or last[1] != "lw" or operands(last[2])[:1] != ["sp"]:
            problems.append("%s: the instruction before it is not the load "
                            "of sp" % where)
        if sp_writes != 1:
            problems.append("%s: sp written %d times in the return interval, "
                            "not once (last)" % (where, sp_writes))
        before = insns[body[0]:start] if body else []
        cleared = False
        for _, m2, ops_text, _ in before:
            ops = operands(ops_text)
            if clears_sie(m2, ops):
                cleared = True
            elif writes_sstatus(m2, ops):
                cleared = False
        if cleared:
            continue
        if sym != trap_entry:
            problems.append("%s: no csrci sstatus clearing SIE before the "
                            "return interval, and %s is not the trap entry"
                            % (where, sym))
            continue
        for s in sorted(reach(graph, sym) - {sym}):
            if graph.get(s, (set(), [False]))[1][0]:
                problems.append("%s: %s, reached from the trap entry, makes "
                                "an indirect call the check cannot follow"
                                % (where, s))
            for _, m2, ops_text, s2 in insns:
                if s2 == s and writes_sstatus(m2, operands(ops_text)):
                    problems.append("%s: %s, reached from the trap entry, "
                                    "writes sstatus (%s %s)"
                                    % (where, s, m2, ops_text))
                    break
    if srets == 0:
        problems.append("no sret in the image")
    problems += tp_problems(insns, trap_entry)
    return problems, srets


def tp_offset(ops_text):
    m = re.match(r"tp,\s*(-?(?:0x)?[0-9a-f]+)\(sp\)$", ops_text.strip())
    return int(m.group(1), 0) if m else None


def tp_problems(insns, trap_entry):
    """The kernel tp reload in the trap entry and its store before every
    return interval, at one offset."""
    problems = []
    reloads = []
    for _, mn, ops_text, sym in insns:
        if sym != trap_entry:
            continue
        if mn in CALLS and TARGET_RE.search(ops_text) and \
                TARGET_RE.search(ops_text).group(1) != sym:
            break
        if mn == "lw" and tp_offset(ops_text) is not None:
            reloads.append(tp_offset(ops_text))
    if len(reloads) != 1:
        problems.append("%s reloads tp %d times before dispatch, not once "
                        "(the kernel tp after a trap from U)"
                        % (trap_entry, len(reloads)))
        return problems
    offset = reloads[0]
    for i, (addr, mn, _, sym) in enumerate(insns):
        if mn != "sret":
            continue
        body = [j for j in range(i) if insns[j][3] == sym]
        sepc = [j for j in body if insns[j][1] == "csrw"
                and operands(insns[j][2])[:1] == ["sepc"]]
        if not sepc:
            continue
        # After the dispatch call, if the symbol makes one: the entry's own
        # save of x4 (the interrupted tp) comes before it.
        calls = [j for j in body if insns[j][1] in CALLS
                 and TARGET_RE.search(insns[j][2])
                 and TARGET_RE.search(insns[j][2]).group(1) != sym]
        start = calls[-1] if calls else -1
        stores = [tp_offset(insns[j][2]) for j in body
                  if start < j < sepc[-1] and insns[j][1] == "sw"
                  and tp_offset(insns[j][2]) is not None]
        if stores != [offset]:
            problems.append("sret at %#x in %s: tp stored at %s before the "
                            "return interval, not once at the entry's "
                            "reload offset %#x" % (addr, sym, stores, offset))
    return problems


GOOD = """\
80000000 <trap_entry>:
80000000:	csrrw	sp, sscratch, sp
80000004:	sw	t0, 0x10(sp)
80000006:	lw	tp, 0x90(sp)
80000008:	jal	0x80000100 <dispatch>
8000000c:	mv	sp, a0
80000010:	lw	t0, 0x7c(sp)
80000012:	sw	tp, 0x90(sp)
80000014:	csrw	sepc, t0
80000018:	lw	t0, 0x80(sp)
8000001c:	andi	t1, t0, 0x100
80000020:	bnez	t1, 0x8000002c <trap_entry+0x2c>
80000024:	addi	t1, sp, 0x90
80000028:	csrw	sscratch, t1
8000002c:	csrw	sstatus, t0
80000030:	lw	ra, 0x0(sp)
80000034:	lw	sp, 0x4(sp)
80000038:	sret
80000040 <resume>:
80000040:	csrci	sstatus, 0x2
80000044:	mv	sp, a0
80000046:	sw	tp, 0x90(sp)
80000048:	lw	t0, 0x7c(sp)
8000004c:	csrw	sepc, t0
80000050:	lw	t0, 0x80(sp)
80000054:	csrw	sstatus, t0
80000058:	lw	ra, 0x0(sp)
8000005c:	lw	sp, 0x4(sp)
80000060:	sret
80000100 <dispatch>:
80000100:	addi	a0, a0, 0x0
80000104:	ret
80000200 <interrupts_on>:
80000200:	csrsi	sstatus, 0x2
80000204:	ret
"""

PLANTS = [
    ("sp restored before the last load",
     ("80000058:	lw	ra, 0x0(sp)\n8000005c:	lw	sp, 0x4(sp)\n",
      "80000058:	lw	sp, 0x4(sp)\n8000005c:	lw	ra, 0x0(sp)\n")),
    ("a store after csrw sstatus",
     ("80000058:	lw	ra, 0x0(sp)\n", "80000058:	sw	ra, 0x0(sp)\n")),
    ("resume without csrci",
     ("80000040:	csrci	sstatus, 0x2\n", "80000040:	nop\n")),
    ("SIE set again after csrci",
     ("80000044:	mv	sp, a0\n", "80000044:	csrsi	sstatus, 0x2\n")),
    ("dispatch reaches a function that sets SIE",
     ("80000100:	addi	a0, a0, 0x0\n",
      "80000100:	jal	0x80000200 <interrupts_on>\n")),
    ("dispatch makes an indirect call",
     ("80000100:	addi	a0, a0, 0x0\n", "80000100:	jalr	a5\n")),
    ("a csrw of stvec in the return interval",
     ("8000001c:	andi	t1, t0, 0x100\n", "8000001c:	csrw	stvec, t0\n")),
    ("a branch out of the return interval",
     ("80000020:	bnez	t1, 0x8000002c <trap_entry+0x2c>\n",
      "80000020:	bnez	t1, 0x80000000 <trap_entry>\n")),
    ("no tp reload in the trap entry",
     ("80000006:	lw	tp, 0x90(sp)\n", "80000006:	nop\n")),
    ("the resume stores tp at another offset",
     ("80000046:	sw	tp, 0x90(sp)\n", "80000046:	sw	tp, 0x8c(sp)\n")),
    ("sp written twice",
     ("80000050:	lw	t0, 0x80(sp)\n", "80000050:	lw	sp, 0x80(sp)\n")),
]


def controls():
    failures = []
    good, n = sret_problems(parse(GOOD.splitlines()), "trap_entry")
    if good or n != 2:
        failures.append("the passing shape was refused: %s" % good)
    for name, (old, new) in PLANTS:
        if GOOD.count(old) != 1:
            failures.append("%s: plant text not found once" % name)
            continue
        bad, _ = sret_problems(parse(GOOD.replace(old, new).splitlines()),
                               "trap_entry")
        if not bad:
            failures.append("%s was accepted" % name)
    asm = {"entry.o": (set(), {"main", "riscv_trap_entry", "stack_top"})}
    takibi = {"main", "riscv_trap_entry", "riscv_trap_dispatch"}
    if asm_takibi_entry_problems({"main", "riscv_trap_entry"}, takibi, asm):
        failures.append("asm-entry: declared entries were refused")
    asm_bad = {"entry.o": (set(), {"main", "riscv_trap_entry",
                                   "riscv_trap_dispatch"})}
    if not asm_takibi_entry_problems({"main", "riscv_trap_entry"}, takibi,
                                     asm_bad):
        failures.append("asm-entry: an undeclared entry was accepted")
    if failures:
        for f in failures:
            print("FAIL riscv32-asm-invariants-controls: %s" % f,
                  file=sys.stderr)
        return 1
    report_pass("riscv32-asm-invariants-controls",
                "the passing trap entry and resume are accepted; sp restored "
                "early, a store after csrw sstatus, a resume without csrci, "
                "SIE set again, a dispatch reaching a SIE writer or an "
                "indirect call, a foreign csrw, a branch out of the interval, "
                "sp written twice, a missing tp reload, a tp store at "
                "another offset and an undeclared assembly entry are refused",
                cases=len(PLANTS) + 3)
    return 0


def main(argv):
    args = argv[1:]
    if args == ["--controls"]:
        return controls()
    takibi_object = entries = trap_entry = None
    rest = []
    while args:
        a = args.pop(0)
        if a == "--takibi-object":
            takibi_object = args.pop(0)
        elif a == "--asm-entries":
            entries = set(args.pop(0).split())
        elif a == "--trap-entry":
            trap_entry = args.pop(0)
        else:
            rest.append(a)
    if not rest or takibi_object is None or entries is None or trap_entry is None:
        print(__doc__, file=sys.stderr)
        return 2
    elf, asm_objects = rest[0], rest[1:]
    problems, srets = sret_problems(disassemble(elf), trap_entry)
    takibi_functions, takibi_defined, _ = nm_symbols(takibi_object)
    asm_symbols = {}
    for obj in asm_objects:
        _, defined, undefined = nm_symbols(obj)
        asm_symbols[obj] = (defined, undefined)
    problems += asm_takibi_entry_problems(entries,
                                          takibi_functions | takibi_defined,
                                          asm_symbols)
    if problems:
        for p in problems:
            print("FAIL riscv32-asm-invariants: %s: %s" % (elf, p),
                  file=sys.stderr)
        return 1
    report_pass("riscv32-asm-invariants",
                "%s: every sret restores sp last after loads only, with SIE "
                "clear; assembly enters Takibi only at %s"
                % (elf, ", ".join(sorted(entries))),
                srets=srets, asm_objects=len(asm_objects))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
