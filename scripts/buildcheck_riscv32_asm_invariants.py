#!/usr/bin/env python3
"""Linked-image check of the riscv32 sret path and assembly entries (#1676).

Usage:
  buildcheck_riscv32_asm_invariants.py KERNEL_ELF --takibi-object OBJ
      --asm-entries "NAME ..." --trap-entry NAME
      --wfi-symbols "NAME ..." ASM_OBJ ...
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
     call the check cannot follow). The same holds for what the symbol
     calls after its csrci: an after_switch hook (#1841).

The hart's kernel tp (#1675): the trap entry reloads tp with exactly one
`lw tp, K(sp)` before it calls dispatch (a trap from U arrives with the
user's tp), and every sret symbol stores it with `sw tp, K(sp)` after its
dispatch call (if any) and before its return interval, with the same K: the frame's compiler-generated
kernel_tp offset.

User memory (#2065): before it calls dispatch, the trap entry clears
sstatus.SUM, which a trap leaves as it was. A load reservation (#2064): every
sret symbol executes an sc.w between its last call and its return interval,
since neither a trap nor sret need end one.

wfi (#1881, the #1875 lost wakeup): a wait loop that sets sstatus.SIE,
tests a flag a trap handler sets, then runs wfi sleeps for good when the
interrupt is taken between the test and the wfi. So

  4. every wfi sits in one of the --wfi-symbols (the parks and the
     #1875 helpers riscv_park_wait and riscv_wait_then_take_interrupt),
     with no call and no sstatus write that may set SIE before it in its
     symbol;
  5. no function that calls riscv_wait_then_take_interrupt sets SIE,
     itself or through any function it calls other than the helper (flow
     insensitive: also a set after the loop is refused). A csrw sstatus
     counts as a set unless its source was last written by an andi that
     clears bit 1.

Assembly is a leaf (#1133): each assembly object enters Takibi only at a
declared entry, as for arm64 (asm_takibi_entry_problems is shared).
"""

import re
import subprocess
import sys

from buildcheck_kernel_asm_invariants import (asm_takibi_entry_problems,
                                              nm_symbols, relocation_counts)
from pass_line import report_pass

LLVM_OBJDUMP = "llvm-objdump-20"
# ASM_GENERATED_SYMBOLS for riscv (#1841): the resume probe's jump and the
# departure that hands a selected frame to the generated restore.
GENERATED_SYMBOLS = {"el0_context_resume": ("user_entry.o", 2)}
SYMBOL_RE = re.compile(r"^([0-9a-f]+) <([^>]+)>:$")
INSN_RE = re.compile(r"^\s*([0-9a-f]+):\s+(.*)$")
TARGET_RE = re.compile(r"<([A-Za-z_.$][\w.$]*)(\+0x[0-9a-f]+)?>")
LOADS = {"lw", "lh", "lhu", "lb", "lbu"}
ALU = {"andi", "addi", "mv", "li", "ori", "xori", "slli", "srli", "and", "or"}
BRANCHES = {"bnez", "beqz", "beq", "bne", "blt", "bge", "bltu", "bgeu"}
CALLS = {"jal", "jalr", "j", "tail", "call", "jr"}
RETURN_CSRS = {"sepc", "sstatus", "sscratch"}
SIE_BIT = 0x2
SUM_BIT = 0x40000


def disassemble(elf):
    out = subprocess.run([LLVM_OBJDUMP, "-d", "--no-show-raw-insn", elf],
                         check=True, capture_output=True, text=True).stdout
    return parse(out.splitlines())


def parse(lines):
    """[(address, mnemonic, operands, symbol)] in text order."""
    insns = []
    starts = []
    symbol = "?"
    for line in lines:
        m = SYMBOL_RE.match(line)
        if m:
            symbol = m.group(2)
            starts.append((int(m.group(1), 16), symbol))
            continue
        m = INSN_RE.match(line)
        if not m:
            continue
        parts = m.group(2).strip().split(None, 1)
        if not parts:
            continue
        insns.append((int(m.group(1), 16), parts[0],
                      parts[1].strip() if len(parts) > 1 else "", symbol))
    return resolve_auipc_calls(insns, starts)


JALR_RE = re.compile(r"^(?:(\w+),\s*)?(-?(?:0x)?[0-9a-f]+)\((\w+)\)")


def resolve_auipc_calls(insns, starts):
    """Name the target of every auipc+jalr pair from the addresses.

    llvm-objdump-20 sign-extends a negative auipc immediate to 64 bits on
    rv32 and so labels every backward far call `<stack_top+0x...>` or
    another wrong symbol (#1881): the call graph missed those edges."""
    starts = sorted(starts)
    out = []
    for i, (addr, mn, ops_text, sym) in enumerate(insns):
        if mn == "jalr" and i > 0 and insns[i - 1][1] == "auipc":
            pa, _, pops, _ = insns[i - 1]
            po = operands(pops)
            m = JALR_RE.match(ops_text.split("<")[0].strip())
            if m and len(po) == 2 and m.group(3) == po[0]:
                target = (pa + (int(po[1], 0) << 12) + int(m.group(2), 0)) \
                    & 0xffffffff
                name = None
                for a, n in starts:
                    if a > target:
                        break
                    name = (n, target - a)
                if name:
                    label = name[0] if name[1] == 0 else \
                        "%s+%#x" % name
                    ops_text = "%s <%s>" % (ops_text.split("<")[0].strip(),
                                            label)
        out.append((addr, mn, ops_text, sym))
    return out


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


def reach(graph, start, stop=()):
    seen, todo = set(), [start]
    while todo:
        s = todo.pop()
        if s in seen or s in stop:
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
        called = set()  # by the symbol after its last csrci
        for _, m2, ops_text, _ in before:
            ops = operands(ops_text)
            if clears_sie(m2, ops):
                cleared = True
                called = set()
            elif writes_sstatus(m2, ops):
                cleared = False
            elif m2 in CALLS and TARGET_RE.search(ops_text) and \
                    TARGET_RE.search(ops_text).group(1) != sym:
                called.add(TARGET_RE.search(ops_text).group(1))
        if cleared:
            reached = set()
            for s in called:
                reached |= reach(graph, s)
        elif sym != trap_entry:
            problems.append("%s: no csrci sstatus clearing SIE before the "
                            "return interval, and %s is not the trap entry"
                            % (where, sym))
            continue
        else:
            reached = reach(graph, sym)
        for s in sorted(reached - {sym}):
            if graph.get(s, (set(), [False]))[1][0]:
                problems.append("%s: %s, reached from it with SIE clear, makes "
                                "an indirect call the check cannot follow"
                                % (where, s))
            for _, m2, ops_text, s2 in insns:
                if s2 == s and writes_sstatus(m2, operands(ops_text)):
                    problems.append("%s: %s, reached from it with SIE clear, "
                                    "writes sstatus (%s %s)"
                                    % (where, s, m2, ops_text))
                    break
    if srets == 0:
        problems.append("no sret in the image")
    problems += tp_problems(insns, trap_entry)
    problems += window_problems(insns, trap_entry)
    problems += reservation_problems(insns)
    return problems, srets


WAIT_HELPER = "riscv_wait_then_take_interrupt"


def sets_sie(insns, sym):
    """The first instruction of sym that may set sstatus.SIE, or None."""
    last = {}
    for addr, mn, ops_text, s in insns:
        if s != sym:
            continue
        ops = operands(ops_text)
        if mn in ("csrs", "csrsi", "csrrs", "csrrsi", "csrwi", "csrrwi") \
                and "sstatus" in ops[:2]:
            try:
                if mn.endswith("i") and int(ops[-1], 0) & SIE_BIT == 0:
                    continue
            except ValueError:
                pass
            # #1894: a register source last written by lui holds a value
            # whose low 12 bits (SIE among them) are zero, such as the
            # breakpoint probe's sstatus.SUM.
            w = last.get(ops[-1])
            if not mn.endswith("i") and w is not None and w[0] == "lui":
                continue
            return "%s %s at %#x" % (mn, ops_text, addr)
        if mn in ("csrw", "csrrw") and "sstatus" in ops[:2]:
            w = last.get(ops[-1])
            if w is None or w[0] != "andi" or len(w[1]) != 3:
                return "%s %s at %#x" % (mn, ops_text, addr)
            try:
                if int(w[1][2], 0) & SIE_BIT:
                    return "%s %s at %#x" % (mn, ops_text, addr)
            except ValueError:
                return "%s %s at %#x" % (mn, ops_text, addr)
        d = dest(mn, ops) if mn not in ("csrw", "csrs", "csrc") else None
        if d is None and mn in ("ori", "or", "xor", "sub", "add", "lui",
                                "auipc", "srai", "sra", "sll", "srl"):
            d = ops[0] if ops else None
        if d is not None:
            last[d] = (mn, ops)
    return None


def wfi_problems(insns, allowed):
    """Rules 4 and 5 (#1881); returns (problems, wfi count)."""
    problems = []
    graph = call_graph(insns)
    wfis = 0
    for i, (addr, mn, _, sym) in enumerate(insns):
        if mn != "wfi":
            continue
        wfis += 1
        where = "wfi at %#x in %s" % (addr, sym)
        if sym not in allowed:
            problems.append("%s: not one of the wait helpers (%s); a flag "
                            "loop waits with %s, called with SIE clear "
                            "(#1875)" % (where, ", ".join(sorted(allowed)),
                                         WAIT_HELPER))
            continue
        for a, m2, ops_text, s2 in insns[:i]:
            if s2 != sym:
                continue
            if m2 in CALLS:
                problems.append("%s: a call (%s %s at %#x) before it in "
                                "the helper" % (where, m2, ops_text, a))
                break
        before = [x for x in insns[:i] if x[3] == sym]
        hit = sets_sie(before, sym)
        if hit:
            problems.append("%s: SIE may be set before it (%s)" % (where, hit))
    for caller, (callees, indirect) in sorted(graph.items()):
        if WAIT_HELPER not in callees or caller == WAIT_HELPER:
            continue
        where = "%s calls %s" % (caller, WAIT_HELPER)
        hit = sets_sie(insns, caller)
        if hit:
            problems.append("%s and sets SIE itself (%s)" % (where, hit))
        if indirect[0]:
            problems.append("%s and makes an indirect call the check cannot "
                            "follow" % where)
        seen = set()
        for c in sorted(callees - {WAIT_HELPER}):
            seen |= reach(graph, c, stop={WAIT_HELPER})
        for s in sorted(seen - {WAIT_HELPER, caller}):
            hit = sets_sie(insns, s)
            if hit:
                problems.append("%s and reaches %s, which may set SIE (%s)"
                                % (where, s, hit))
    return problems, wfis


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


def leaves_symbol(mnemonic, ops_text, sym):
    target = TARGET_RE.search(ops_text)
    return mnemonic in CALLS and target and target.group(1) != sym


def window_problems(insns, trap_entry):
    """The trap entry clears SUM before the dispatch call."""
    loaded = {}
    for _, mn, ops_text, sym in insns:
        if sym != trap_entry:
            continue
        if leaves_symbol(mn, ops_text, sym):
            break
        ops = operands(ops_text)
        if (mn == "csrrc" and ops[1:2] == ["sstatus"]
                and loaded.get(ops[2], 0) & SUM_BIT):
            return []
        if mn == "lui":
            loaded[ops[0]] = int(ops[1], 0) << 12
        elif dest(mn, ops):
            loaded[dest(mn, ops)] = 0
    return ["%s calls dispatch without clearing sstatus.SUM: its handler "
            "would run with user memory open" % trap_entry]


def reservation_problems(insns):
    """An sc.w between the last call and each return interval."""
    problems = []
    for i, (addr, mn, _, sym) in enumerate(insns):
        if mn != "sret":
            continue
        ended = False
        for _, m2, ops_text, s2 in insns[:i]:
            if s2 != sym:
                continue
            if leaves_symbol(m2, ops_text, sym):
                ended = False
            elif m2.startswith("sc.w"):
                ended = True
            elif m2.startswith("lr.w"):
                ended = False
        if not ended:
            problems.append("sret at %#x in %s: no sc.w after the last call, "
                            "so a load reservation of the interrupted context "
                            "may outlive the trap" % (addr, sym))
    return problems


GOOD = """\
80000000 <trap_entry>:
80000000:	csrrw	sp, sscratch, sp
80000001:	lui	t1, 0x40
80000002:	csrrc	t1, sstatus, t1
80000004:	sw	t0, 0x10(sp)
80000006:	lw	tp, 0x90(sp)
80000008:	jal	0x80000100 <dispatch>
8000000c:	mv	sp, a0
8000000e:	sc.w	zero, t0, (sp)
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
80000045:	jal	0x80000100 <dispatch>
80000046:	sw	tp, 0x90(sp)
80000047:	sc.w	zero, t0, (sp)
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
    ("the resume's after_switch hook sets SIE",
     ("80000045:	jal	0x80000100 <dispatch>\n",
      "80000045:	jal	0x80000200 <interrupts_on>\n")),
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
    ("a trap entry that leaves SUM as it was",
     ("80000002:	csrrc	t1, sstatus, t1\n", "80000002:	csrr	t1, sstatus\n")),
    ("a trap entry that clears another bit",
     ("80000001:	lui	t1, 0x40\n", "80000001:	lui	t1, 0x80\n")),
    ("a trap entry without an sc.w",
     ("8000000e:	sc.w	zero, t0, (sp)\n", "8000000e:	nop\n")),
    ("a resume without an sc.w",
     ("80000047:	sc.w	zero, t0, (sp)\n", "80000047:	nop\n")),
    ("sp written twice",
     ("80000050:	lw	t0, 0x80(sp)\n", "80000050:	lw	sp, 0x80(sp)\n")),
]


# #1881: a park, the two #1875 helpers and a flag loop that calls the wait
# helper through a backward auipc+jalr (objdump labels it <stack_top+...>).
WFI_GOOD = """\
80000000 <park>:
80000000:	wfi
80000004:	j	0x80000000 <park>
80000100 <interrupts_on>:
80000100:	csrr	a0, sstatus
80000104:	ori	a0, a0, 0x2
80000108:	csrw	sstatus, a0
8000010c:	ret
80000110 <interrupts_off>:
80000110:	csrr	a0, sstatus
80000114:	andi	a0, a0, -0x3
80000118:	csrw	sstatus, a0
8000011c:	ret
80000120 <riscv_wait_then_take_interrupt>:
80000120:	addi	sp, sp, -0x10
80000124:	wfi
80000128:	jal	0x80000100 <interrupts_on>
8000012c:	jal	0x80000110 <interrupts_off>
80000130:	ret
80001000 <arm>:
80001000:	ret
80001100 <sum_on>:
80001100:	lui	t0, 0x40
80001104:	csrs	sstatus, t0
80001108:	ret
80002000 <flag_loop>:
80002000:	jal	0x80000110 <interrupts_off>
80002004:	jal	0x80001000 <arm>
80002006:	jal	0x80001100 <sum_on>
80002008:	lw	a0, 0x0(s1)
8000200c:	bnez	a0, 0x8000201c <flag_loop+0x1c>
80002010:	auipc	ra, 0xffffe
80002014:	jalr	0x110(ra) <stack_top+0xfffe0110>
80002018:	j	0x80002008 <flag_loop+0x8>
8000201c:	ret
"""
WFI_ALLOWED = {"park", "riscv_wait_then_take_interrupt"}

WFI_PLANTS = [
    ("SIE set in the flag loop before it waits",
     ("80002000:	jal	0x80000110 <interrupts_off>\n",
      "80002000:	jal	0x80000100 <interrupts_on>\n")),
    ("a callee of the flag loop that sets SIE",
     ("80001000:	ret\n", "80001000:	csrsi	sstatus, 0x2\n")),
    ("an inline SIE set by csrw from an or",
     ("80002004:	jal	0x80001000 <arm>\n",
      "80002004:	csrw	sstatus, a0\n")),
    ("a csrs sstatus from a register not last written by lui (#1894)",
     ("80001100:	lui	t0, 0x40\n", "80001100:	addi	t0, zero, 0x2\n")),
    ("a wfi in the flag loop itself (the removed riscv_wait_for_interrupt "
     "inlined)",
     ("80002018:	j	0x80002008 <flag_loop+0x8>\n", "80002018:	wfi\n")),
    ("the helper sets SIE before its wfi",
     ("80000120:	addi	sp, sp, -0x10\n", "80000120:	csrsi	sstatus, 0x2\n")),
    ("the helper calls before its wfi",
     ("80000120:	addi	sp, sp, -0x10\n",
      "80000120:	jal	0x80000100 <interrupts_on>\n")),
]


def controls():
    failures = []
    good, n = wfi_problems(parse(WFI_GOOD.splitlines()), WFI_ALLOWED)
    if good or n != 2:
        failures.append("the passing wfi shapes were refused: %s" % good)
    unresolved = [x for x in parse(WFI_GOOD.splitlines())
                  if "stack_top" in x[2]]
    if unresolved:
        failures.append("a backward auipc+jalr call stayed unresolved: %s"
                        % unresolved)
    for name, (old, new) in WFI_PLANTS:
        if WFI_GOOD.count(old) != 1:
            failures.append("%s: plant text not found once" % name)
            continue
        bad, _ = wfi_problems(parse(WFI_GOOD.replace(old, new).splitlines()),
                              WFI_ALLOWED)
        if not bad:
            failures.append("%s was accepted" % name)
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
    if asm_takibi_entry_problems({"main", "riscv_trap_entry"}, takibi, asm,
                                 generated=GENERATED_SYMBOLS):
        failures.append("asm-entry: declared entries were refused")
    asm_bad = {"entry.o": (set(), {"main", "riscv_trap_entry",
                                   "riscv_trap_dispatch"})}
    if not asm_takibi_entry_problems({"main", "riscv_trap_entry"}, takibi,
                                     asm_bad, generated=GENERATED_SYMBOLS):
        failures.append("asm-entry: an undeclared entry was accepted")
    resume = {"user_entry.o": (set(), {"el0_context_resume"})}
    for count, ok in ((2, True), (3, False)):
        if bool(asm_takibi_entry_problems(
                set(), {"el0_context_resume"}, resume,
                {"user_entry.o": {"el0_context_resume": count}},
                GENERATED_SYMBOLS)) == ok:
            failures.append("asm-entry: %d references to the generated "
                            "resume were misjudged" % count)
    if failures:
        for f in failures:
            print("FAIL riscv32-asm-invariants-controls: %s" % f,
                  file=sys.stderr)
        return 1
    report_pass("riscv32-asm-invariants-controls",
                "the passing trap entry and resume are accepted; sp restored "
                "early, a store after csrw sstatus, a resume without csrci, "
                "SIE set again, a dispatch or an after_switch hook "
                "reaching a SIE writer, a dispatch reaching an "
                "indirect call, a foreign csrw, a branch out of the interval, "
                "sp written twice, a handler with user memory open, a load "
                "reservation that outlives the trap, a missing tp reload, a tp store at "
                "another offset and an undeclared assembly entry are refused; "
                "a flag loop calling the wait helper through a backward "
                "auipc call is accepted, and SIE set in or under the loop, a "
                "wfi outside the helpers and a helper that sets SIE or calls "
                "before its wfi are refused",
                cases=len(PLANTS) + len(WFI_PLANTS) + 4)
    return 0


def main(argv):
    args = argv[1:]
    if args == ["--controls"]:
        return controls()
    takibi_object = entries = trap_entry = wfi_symbols = None
    rest = []
    while args:
        a = args.pop(0)
        if a == "--takibi-object":
            takibi_object = args.pop(0)
        elif a == "--asm-entries":
            entries = set(args.pop(0).split())
        elif a == "--wfi-symbols":
            wfi_symbols = set(args.pop(0).split())
        elif a == "--trap-entry":
            trap_entry = args.pop(0)
        else:
            rest.append(a)
    if not rest or takibi_object is None or entries is None or trap_entry is None \
            or wfi_symbols is None:
        print(__doc__, file=sys.stderr)
        return 2
    elf, asm_objects = rest[0], rest[1:]
    insns = disassemble(elf)
    problems, srets = sret_problems(insns, trap_entry)
    wfi_bad, wfis = wfi_problems(insns, wfi_symbols)
    problems += wfi_bad
    takibi_functions, takibi_defined, _ = nm_symbols(takibi_object)
    asm_symbols, relocations = {}, {}
    for obj in asm_objects:
        _, defined, undefined = nm_symbols(obj)
        asm_symbols[obj] = (defined, undefined)
        relocations[obj] = relocation_counts(obj)
    problems += asm_takibi_entry_problems(entries,
                                          takibi_functions | takibi_defined,
                                          asm_symbols, relocations,
                                          GENERATED_SYMBOLS)
    if problems:
        for p in problems:
            print("FAIL riscv32-asm-invariants: %s: %s" % (elf, p),
                  file=sys.stderr)
        return 1
    report_pass("riscv32-asm-invariants",
                "%s: every sret restores sp last after loads only, with SIE "
                "clear; every wfi is in a wait helper with SIE clear before "
                "it, and no caller of %s sets SIE; assembly enters Takibi "
                "only at %s" % (elf, WAIT_HELPER, ", ".join(sorted(entries))),
                srets=srets, wfis=wfis, asm_objects=len(asm_objects))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
