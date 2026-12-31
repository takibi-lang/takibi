#!/usr/bin/env python3
"""No wait for another CPU where interrupts may be masked (GitHub issue #2737).

AMD64 masks interrupts with `cli` (maintainer decision on #2703), so a CPU
that waits for another with interrupts masked can wait for ever: x86 flushes a
remote TLB by interrupting the other CPU, and a lock holder may be doing just
that. arm64 broadcasts the invalidation in hardware and shows no symptom, so
the places are found in the arm64 build.

Two kinds of place are listed, each with where the mask starts:

  flush  a broadcast TLB invalidation that is reached with interrupts maybe
         masked. The place is the call into kernel/arch/*/mm/ from outside it
         that leads to a `tlbi ...is`, and also a call inside that directory
         under a mask that the code there took itself. A call of an
         invalidation of NO_REMOTE, of an address space that no CPU has
         loaded, is none.
  wait   the acquire of a lock below the masking rank (< 40) whose holder may
         be flushing, or waiting for such a lock: the address space's maps
         lock, and the sleeping locks above it. A lock is told from another of
         its class by the guard type that the acquire hands out. A wrapper's
         own acquire is listed where the wrapper masked around it.

The list is scripts/irq_wait_sites.tsv. A place that is not in it is refused,
and so is a row that no kernel shows any more, so the list only shrinks
(GitHub issue #2738) unless a new row is reviewed in.

The facts are the compiler's (--facts irqmask.tsv and heldguards.tsv): whether
interrupts may be masked at a call, from the checker's #809 walk and the held
mask guards. Both are "may" answers, joined over all paths, so a place can be
listed that no execution reaches masked. What is not seen: assembly (the mask
at each entry is the table below), a mask written to the interrupt controller
with no effect word, an extern that returns masked and does not say masks_irq,
a wait that is neither a lock nor a flush (a loop on another CPU's word or
tick), whether an entry changed from absent to present (x86 needs no flush), and whether
another CPU can be there at all (boot).

Usage: buildcheck_irq_wait.py <main.o.facts dir>...
"""

import collections
import csv
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from buildcheck_kernel_asm_invariants import OPEN_AFTER_DAIFCLR  # noqa: E402
from pass_line import report_pass  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
LIST = ROOT / "scripts" / "irq_wait_sites.tsv"

# The broadcast invalidations: the compiler's builtins `tlbi_..is`.
FLUSH = re.compile(r"tlbi_\w+is")
ARCH_MM = re.compile(r"(^|/)kernel/arch/[^/]+/mm/")
ACQUIRES = re.compile(r"acquires_lock_(\d+)_(\w+)$")
MASKING_RANK = 40

# Declare an acquisition and never wait.
NO_WAIT = {"task_mutex_trylock"}

# Invalidate an address space that no CPU has loaded, so a port that flushes
# other CPUs by interrupting them sends nothing: a call is no wait (maintainer
# decision on #2738). The premise is kernel/mm/address_space.tkb's RootLeft.
NO_REMOTE = {"mmu_tlb_invalidate_unloaded_asid"}

# Entries from outside are taken as masked: the hardware masks on every
# exception, and boot starts masked. These are not; each is a claim about
# assembly, which the compiler does not see.

# el0_sync_body clears DAIF.I before it calls the ones of OPEN_AFTER_DAIFCLR,
# which buildcheck_kernel_asm_invariants.py holds the linked image to.
OPEN_ENTRIES = {
    **{name: "DAIFClr before the call" for name in OPEN_AFTER_DAIFCLR},
    # Only a debugger calls these.
    "kernel_process_trace_report": "debugger entry",
    "page_owner_description": "debugger entry",
}
# el0_sync_body goes on to these after the calls above return, with whatever
# they left; the compiler says whether one of them may return masked.
AFTER = OPEN_AFTER_DAIFCLR
AFTER_ENTRIES = {
    "kernel_syscall_resume_return", "kernel_syscall_block_return",
    "kernel_syscall_clone_child_return", "kernel_syscall_clone_parent_return",
    "kernel_syscall_init_exit",
}
# Functions with these words are entered masked.
MASKED_ROLES = {"interrupt", "exception", "nmi"}

COLUMNS = ["kind", "at", "operation", "masked_by", "how"]


def read_tsv(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE))


def words(cell):
    return [] if cell == "-" else cell.split(",")


class Program:
    """One kernel's facts."""

    def __init__(self, rows, held):
        self.functions, self.calls, self.entries, self.values = {}, [], [], {}
        scoped = []
        for row in rows:
            kind = row["kind"]
            if kind == "function":
                self.functions[row["from"]] = row
            elif kind == "call":
                self.calls.append(row)
            elif kind == "entry":
                self.entries.append(row)
            elif kind == "value":
                self.values.setdefault(row["to"], row["from"])
            elif kind == "scoped":
                scoped.append(dict(row, kind="call", state="entry", guards="-",
                                   file="-", line="0"))
        self.calls += scoped
        self.held = held
        self.callees = collections.defaultdict(list)
        self.callers = collections.defaultdict(list)
        for call in self.calls:
            self.callees[call["from"]].append(call)
            self.callers[call["to"]].append(call)

    def name(self, key):
        row = self.functions.get(key)
        return row["to"] if row else key

    def path(self, key):
        row = self.functions.get(key)
        return row["file"] if row else "-"

    def place(self, key):
        path = self.path(key)
        return self.name(key) if path == "-" else f"{path}:{self.name(key)}"

    def word_of(self, key):
        row = self.functions.get(key)
        return words(row["effects"]) if row else []

    def returns(self, key):
        row = self.functions.get(key)
        return set(words(row["guards"])) if row else set()

    def acquired(self, key):
        """The ranked classes that a call of the function takes and waits for."""
        if self.name(key) in NO_WAIT:
            return []
        return [(int(m.group(1)), m.group(2)) for w in self.word_of(key)
                if (m := ACQUIRES.match(w))]

    def lock_of(self, call):
        """The guard types of the lock that the acquiring call takes, or an
        empty set when no result names one."""
        callee, caller = call["to"], call["from"]
        found = self.returns(callee) or self.returns(caller)
        if found:
            return found
        for other in self.callees[caller]:
            if any(w.startswith("lock_guard_") for w in self.word_of(other["to"])):
                found = found | self.returns(other["to"])
        return found

    def reaching(self, seeds, through=lambda call: True):
        """The functions that reach one of `seeds`, those included."""
        found = set(seeds)
        todo = list(seeds)
        while todo:
            for call in self.callers[todo.pop()]:
                if through(call) and call["from"] not in found:
                    found.add(call["from"])
                    todo.append(call["from"])
        return found

    def wait_calls(self, holding):
        """The calls that may wait for a lock that a flush is made under."""
        found = []
        for call in self.calls:
            ranks = self.acquired(call["to"])
            if not ranks or min(rank for rank, _ in ranks) >= MASKING_RANK:
                continue
            # A wrapper's own acquire is answered at the calls of the wrapper,
            # unless the wrapper masked interrupts itself, or its rank is one
            # whose calls are not looked at.
            outer = self.acquired(call["from"])
            if (outer and min(rank for rank, _ in outer) < MASKING_RANK
                    and "masked" not in words(call["state"])):
                continue
            lock = self.lock_of(call)
            if not lock or lock & holding:
                found.append(call)
        return found

    def holding(self, flush):
        """The guard types of the non-masking locks that may be held across a
        flush, or across the wait for such a lock."""
        holding = set()
        while True:
            busy = self.reaching(set(flush) | {c["from"] for c in self.wait_calls(holding)})
            more = set(holding)
            for row in self.held:
                if (row.get("state") in ("held", "maybe-held") and row.get("guard_type")
                        and int(row["rank"]) < MASKING_RANK and row["callee"] in busy):
                    more.add(row["guard_type"])
            if more == holding:
                return holding
            holding = more

    def roots(self):
        """The functions that are entered masked without a Takibi caller, and
        the entry claims that name nothing."""
        externals = {self.name(r["from"]) for r in self.entries if r["to"] == "external"}
        returns_masked = any(
            row["state"] == "masked" for row in self.functions.values()
            if row["to"] in AFTER)
        open_names = set(OPEN_ENTRIES)
        if not returns_masked:
            open_names |= AFTER_ENTRIES
        roots = {r["from"] for r in self.entries
                 if r["from"] in self.functions and self.name(r["from"]) not in open_names}
        roots |= {key for key, row in self.functions.items()
                  if MASKED_ROLES & set(words(row["effects"]))}
        stale = (set(OPEN_ENTRIES) | AFTER_ENTRIES) - externals
        return roots, stale

    def analyse(self):
        """(rows, problems, holding, flush operations seen)."""
        flush = {c["to"] for c in self.calls if FLUSH.fullmatch(c["to"])}
        holding = self.holding(flush)
        roots, stale = self.roots()
        masked_edge = lambda call: (call["state"] != "-"
                                    and self.name(call["to"]) not in NO_REMOTE)
        flushing = self.reaching(flush, masked_edge)

        # Which functions may be entered masked.
        entered = set(roots)
        todo = list(roots)
        todo += [c["to"] for c in self.calls
                 if "masked" in c["state"] and c["to"] not in entered]
        entered.update(todo)
        while todo:
            for call in self.callees[todo.pop()]:
                if call["state"] != "-" and call["to"] not in entered:
                    entered.add(call["to"])
                    todo.append(call["to"])

        def arch(key):
            return bool(ARCH_MM.search(self.path(key)))

        # A call inside kernel/arch/*/mm/ is a place of its own only where that
        # code masked interrupts: otherwise the calls into it answer.
        places = [("flush", c) for c in self.calls
                  if c["to"] in flushing
                  and (not arch(c["from"]) or "masked" in words(c["state"]))
                  and self.name(c["to"]) not in NO_REMOTE
                  and (arch(c["to"]) or c["to"] in flush)]
        places += [("wait", c) for c in self.wait_calls(holding)]

        rows = set()
        for kind, place in places:
            at, operation = self.place(place["from"]), self.name(place["to"])
            seen = set()
            todo = [place]
            while todo:
                call = todo.pop()
                state, caller = words(call["state"]), call["from"]
                if "masked" in state:
                    how = "mask" if call["guards"] == "-" else call["guards"]
                    rows.add((kind, at, operation, self.place(caller), how))
                if "entry" in state:
                    if caller in roots:
                        rows.add((kind, at, operation, self.place(caller), "entry"))
                    if caller in entered and caller not in seen:
                        seen.add(caller)
                        todo.extend(self.callers[caller])

        problems = [f"the entry table names {n}, which is no entry from outside"
                    for n in sorted(stale)]
        # A call through a value goes to an unknown function, so no function
        # used as a value may flush or wait.
        busy = self.reaching(set(flush) | {c["from"] for c in self.wait_calls(holding)})
        for key in sorted(self.values):
            if key in busy:
                problems.append(
                    f"{self.place(key)} is used as a value and reaches a flush or "
                    "a wait; a call through a value is not followed")
        return rows, problems, holding, flush


def chain(program, row):
    """A shortest way from where the mask starts to the place, to read."""
    kind, at, operation, origin, _ = row
    starts = [k for k in program.functions if program.place(k) == origin]
    goal = {k for k in program.functions if program.place(k) == at}
    queue = [[s] for s in starts]
    seen = set(starts)
    while queue:
        way = queue.pop(0)
        if way[-1] in goal:
            return " -> ".join([program.name(k) for k in way] + [operation])
        for call in program.callees[way[-1]]:
            if call["state"] != "-" and call["to"] not in seen:
                seen.add(call["to"])
                queue.append(way + [call["to"]])
    return "?"


def read_list(path):
    rows = set()
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        fields = tuple(line.split("\t"))
        if len(fields) != len(COLUMNS):
            raise ValueError(f"{path.name}:{number}: expected {len(COLUMNS)} "
                             "tab-separated fields")
        if fields in rows:
            raise ValueError(f"{path.name}:{number}: a row listed twice")
        rows.add(fields)
    return rows


def planted(calls, entries=("root_open_entry",), values=(), held=()):
    """A program of planted rows for the controls."""
    def function(key, effects="-", guards="-", path="kernel/x.tkb"):
        return {"kind": "function", "from": key, "to": key, "state": "-",
                "guards": guards, "file": path, "line": "1", "effects": effects}
    rows = [
        function("maps_hold", "acquires_lock_30_maps", "Maps"),
        function("other_take", "acquires_lock_30_other", "Other"),
        function("masking_take", "acquires_lock_40_run", "Run"),
        function("flush_user"), function("masker"), function("opener"),
        function("root_entry"), function("root_open_entry"),
        function("mm_change", path="kernel/arch/arm64/mm/mmu.tkb"),
        function("handler", "interrupt"),
        function("maps_wrapper", "acquires_lock_30_maps", "Maps"),
        function("masking_wrapper", "acquires_lock_40_outer", "Run"),
        function("mmu_tlb_invalidate_unloaded_asid",
                 path="kernel/arch/arm64/mm/mmu.tkb"),
    ]
    rows += [{"kind": "call", "from": a, "to": b, "state": s, "guards": "-",
              "file": "-", "line": "1", "effects": "-"} for a, b, s in calls]
    rows += [{"kind": "entry", "from": e, "to": "external"} for e in entries]
    rows += [{"kind": "value", "from": "masker", "to": v} for v in values]
    return Program(rows, [{"state": "held", "guard_type": g, "rank": r,
                           "callee": c} for g, r, c in held])


def controls():
    """Each rule, on rows that are planted to break it or to keep it."""
    change = ("mm_change", "tlbi_vae1is", "entry")
    hold = [("Maps", "30", "flush_user"), ("Run", "40", "flush_user")]
    flush_under_maps = ("flush_user", "mm_change", "entry")

    def found(calls, change=change, **kw):
        calls = calls if change is None else calls + [change]
        rows, problems, _, _ = planted(calls, held=hold, **kw).analyse()
        return {(r[0], r[1].split(":")[-1], r[3].split(":")[-1]) for r in rows}, problems

    cases = [
        ("a flush under a bare mask",
         [("flush_user", "mm_change", "masked")], {}, {("flush", "flush_user", "flush_user")}),
        ("a flush in a callee of a masked call",
         [("masker", "flush_user", "masked"), flush_under_maps], {},
         {("flush", "flush_user", "masker")}),
        ("an open flush", [flush_under_maps], {}, set()),
        ("an unmask before the flush",
         [("masker", "opener", "masked"), ("opener", "flush_user", "-"),
          flush_under_maps], {}, set()),
        ("the maps lock under a mask",
         [("masker", "maps_hold", "masked"), flush_under_maps], {},
         {("wait", "masker", "masker")}),
        ("a lock no flush is made under",
         [("masker", "other_take", "masked"), flush_under_maps], {}, set()),
        ("a masking lock is no wait of this kind",
         [("masker", "masking_take", "masked"), flush_under_maps], {}, set()),
        ("an entry that the table does not name is masked",
         [("root_entry", "maps_hold", "entry"), flush_under_maps],
         {"entries": ("root_entry",)}, {("wait", "root_entry", "root_entry")}),
        ("an invalidation of a root no CPU has loaded waits for none",
         [("masker", "mmu_tlb_invalidate_unloaded_asid", "masked"),
          ("mmu_tlb_invalidate_unloaded_asid", "mm_change", "entry")], {}, set()),
        ("an interrupt function is masked",
         [("handler", "maps_hold", "entry"), flush_under_maps], {},
         {("wait", "handler", "handler")}),
        ("a mask taken inside arch/mm around its own flush",
         [("flush_user", "mm_change", "-"),
          ("mm_change", "tlbi_vae1is", "masked")],
         {"change": None}, {("flush", "mm_change", "mm_change")}),
        ("a mask taken inside a wrapper around its acquire",
         [("maps_wrapper", "maps_hold", "masked"),
          ("flush_user", "maps_wrapper", "-"), flush_under_maps], {},
         {("wait", "maps_wrapper", "maps_wrapper")}),
        ("an open acquire inside a wrapper is answered at the wrapper",
         [("masker", "maps_wrapper", "masked"),
          ("maps_wrapper", "maps_hold", "entry"), flush_under_maps], {},
         {("wait", "masker", "masker")}),
        ("a wrapper at the masking rank hides no wait below it",
         [("masker", "masking_wrapper", "masked"),
          ("masking_wrapper", "maps_hold", "entry"), flush_under_maps], {},
         {("wait", "masking_wrapper", "masker")}),
    ]
    for label, calls, kw, expected in cases:
        rows, _ = found(calls, **kw)
        if rows != expected:
            return f"{label}: found {sorted(rows)}, expected {sorted(expected)}"
    _, problems = found([flush_under_maps], values=("flush_user",))
    if not any("used as a value" in p for p in problems):
        return "a flushing function used as a value was accepted"
    return None


def main(argv):
    if not argv:
        sys.exit("usage: buildcheck_irq_wait.py <main.o.facts dir>...")
    failed = controls()
    if failed:
        print(f"ERROR irq-wait: control judged wrongly: {failed}")
        return 1
    found, problems, chains = set(), [], {}
    for facts in argv:
        d = Path(facts)
        program = Program(read_tsv(d / "irqmask.tsv"), read_tsv(d / "heldguards.tsv"))
        rows, bad, holding, flush = program.analyse()
        # Facts that lost the maps lock or the flushes would pass any list.
        if "AddressSpaceMaps" not in holding or "tlbi_vae1is" not in flush:
            problems.append(f"{d}: the maps lock is not held across a flush in "
                            "these facts; the check would reason about nothing")
        problems += [f"{d}: {p}" for p in bad]
        for row in rows - found:
            chains[row] = chain(program, row)
        found |= rows
    listed = read_list(LIST)
    for row in sorted(found - listed):
        problems.append(
            "interrupts may be masked at a place that waits for another CPU "
            f"(#2737): {chains[row]}\n  unmask before it, or move it out of the "
            f"masked section; the row would be:\n  " + "\t".join(row))
    for row in sorted(listed - found):
        problems.append(f"{LIST.name} lists a place no kernel shows any more; "
                        "remove the row:\n  " + "\t".join(row))
    for problem in problems:
        print(f"ERROR irq-wait: {problem}")
    if problems:
        return 1
    places = {r[:3] for r in found}
    report_pass("irq-wait",
                f"{len(found)} listed rows, {len(places)} places that wait for "
                "another CPU where interrupts may be masked; no new one, no "
                "stale row; controls passed",
                rows=len(found), places=len(places), tables=len(argv))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError) as error:
        sys.exit(f"ERROR irq-wait: {error}")
