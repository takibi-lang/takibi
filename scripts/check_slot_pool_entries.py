#!/usr/bin/env python3
"""An operation holds one slot of a scratch pool at a time (#638).

Per-operation scratch that an operation holds across a call that may block
lives in a pool of KERNEL_MAX_CORES slots, handed out as a linear token:
kernel/fs/ext2/ext2.tkb's Ext2Slot (slice 2) and
kernel/drivers/block/memory.tkb's BlockSlot (slice 3) and
kernel/mm/process_image.tkb's ProcessImageSlot (the exec staging) and
kernel/init/exec.tkb's ExecWindowSlot (the exec's ELF metadata). The compiler checks
each token: released on every path, never released twice, never used after
release. What it does not check is how many tokens of one pool an operation
holds. If a function that holds a slot called a public entry point, which
acquires its own, one operation would hold two; with every CPU doing that,
every slot is held by an operation waiting in the acquire for another, and
the pool deadlocks.

So, per pool, the entry points -- the functions that call the acquire --
must be leaves of the file's call graph from the inside: no function in the
pool's file names one, and none of them is itself handed a slot. Internal
work takes the caller's slot as a `borrow` parameter instead. The whole-kernel
nesting, sleep and return checks also cover other kernel files: BlockSlot is
intentionally borrowed by block_cache.tkb, so file isolation is not a general
premise.

SyscallSlot (kernel/kernel/syscall.tkb) is a pool whose entry points the
same file's dispatcher calls, so "never called from inside the file" cannot
hold for it. Its rule is the one the leaf rule approximates: no function
that holds a slot -- one handed a SyscallSlot, or one that acquires it --
reaches an entry point through the file's call graph.

Function names used as values are conservative graph edges too. A function
that reaches an acquire, mutation lock or scheduler sleep cannot be captured
as a callback: a global, field,
argument or returned function value could later be invoked by a holder with
no graph edge to its installer. This check does not prove nonescape, so even
a local nonholder alias is refused; direct nonholder calls remain allowed.

No slot is held across an event wait (maintainer, 2026-10-17, relaxed by
D40 4 a on #1586 from "a sleeping wait"). An event sleep -- the syscall's
SyscallAction::Block, kernel_syscall_block_return, one of process.tkb's
kernel_process_block_* functions -- must not be reachable from a
slot-holding function of any pool through the kernel's call graph (names
resolved over every kernel .tkb file, so a cross-file path counts), and a
pool's token never appears in a return type other than its acquire's, so it
cannot outlive the function that acquired it and be carried to the sleep.
Lock sleeps go through LOCK_SLEEPS, the one in-place sleep a TaskMutex, the
ext2 reader drain and a full slot pool use; they are allowed under a slot,
because the nesting order below keeps every lock a holder sleeps for inside
its slots, and a full pool's acquire sleeps too (task_mutex_wait.tkb).

Pools nest in one order, with the ext2 mutation lock outside them all (#993):
under preemption holders can outnumber cores, every slot of a pool can be held
at once, and a holder waiting for something outer completes a cycle. So over
the whole kernel call graph no holder of a pool reaches the mutation lock, or
the acquire of a pool ranked the same or further out (RANK). Also no function
handed a guard of a lower-level TaskMutex reaches any pool's acquire: those
guards are inside every pool. kernel/models/SlotPool.tla is the protocol.

BlockSlot also covers kernel/drivers/block/block_cache.tkb, whose entry
arrays are owned_by(BlockSlot.index, ...) (#1159): its functions take the
BlockSlot itself, so the compiler, not a caller list, ties an entry to its
holder.
"""

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_skeleton, function_header, kernel_tree, per_file

ROOT = Path(__file__).resolve().parent.parent
# (file, acquire, token, rule): "leaf" -- no function in the file names an
# entry point; "holders" -- no slot holder reaches one.
POOLS = [
    ("kernel/fs/ext2/ext2.tkb", "ext2_slot_acquire", "Ext2Slot", "leaf"),
    ("kernel/drivers/block/memory.tkb", "block_slot_acquire", "BlockSlot",
     "leaf"),
    ("kernel/mm/process_image.tkb", "process_image_slot_acquire",
     "ProcessImageSlot", "leaf"),
    ("kernel/kernel/syscall.tkb", "syscall_slot_acquire", "SyscallSlot",
     "holders"),
    ("kernel/init/exec.tkb", "exec_window_slot_acquire",
     "ExecWindowSlot", "leaf"),
]
# Nesting: a holder may reach only higher numbers. Syscall and exec scratch are
# siblings: neither reaches the other today, and equal ranks keep it so.
MUTATION_LOCK_FILE = "kernel/fs/ext2/mutation_lock.tkb"
MUTATION_TAKES = {"ext2_mutation_take": MUTATION_LOCK_FILE,
                  "ext2_mutation_try_take": MUTATION_LOCK_FILE,
                  "ext2_mkdir_mutation_take": "kernel/kernel/syscall.tkb"}
RANK = {**dict.fromkeys(MUTATION_TAKES, 0), "syscall_slot_acquire": 1,
        "exec_window_slot_acquire": 1, "process_image_slot_acquire": 2,
        "ext2_slot_acquire": 3, "ext2_name_slot_take": 3, "block_slot_acquire": 4,
        "block_slot_acquire_from": 4}
# memory.tkb's locality wrapper and block_slot.tkb's existing backing mint
# acquire the same pool. This names an existing issuer, not another pool.
# The namespace wrapper checks the mutation guard and hands the same slot
# pool to the preflight caller. Track its callers as slot holders.
ACQUIRE_ALIASES = {
    "block_slot_acquire": ("block_slot_acquire_from",),
    "ext2_slot_acquire": ("ext2_name_slot_take",),
}
# Guards of TaskMutexes that sit below every pool.
INNER_GUARDS = ["BlockDeviceGuard", "TcpConnectionOwner", "XhciRingGuard",
                "MscDmaGuard"]
# The in-place lock sleep (#1586): not an event wait, so not followed.
LOCK_SLEEPS = frozenset({"kernel_process_sleep_in_place"})
# The scheduler sleeps a syscall takes after its handler returns.
SLEEP = re.compile(r"^(?:kernel_process_block_\w+|kernel_syscall_block_return)$")
IDENTIFIER = re.compile(r"\b[A-Za-z_]\w*\b")
DIRECT_ARGUMENTS = re.compile(r"\s*\(")
FUNCTION = function_header(suffix=r"\s*\(")


SELECTED_RESTORE_FILE = "kernel/arch/arm64/kernel/exception_frame.tkb"
SELECTED_RESTORE = "el0_selected_context_resume"
SELECTED_HOOK = "kernel_process_selected_el0_stack_switch_complete"
# Each architecture's one declaration of it, with its frame type. riscv32's is
# type-checked only: no image links it, so no linked gate reads its edge yet
# (#1841).
SELECTED_RESTORE_FRAMES = {
    SELECTED_RESTORE_FILE: "ExceptionFrame",
    "kernel/arch/riscv/kernel/user_entry.tkb": "TrapFrame",
}
_SELECTED_RESTORE_DECL = re.compile(
    rf"(?m)^[ \t]*(?P<kind>exception_restore)\s+(?P<entry>{SELECTED_RESTORE})\s*\{{"
    rf"\s*frame:\s*(?P<frame>\w+);\s*after_switch:\s*(?P<hook>{SELECTED_HOOK});\s*\}}"
)


def selected_restore_declaration(code, frame="ExceptionFrame"):
    """Locate the two declaration tokens whose edge the linked gate verifies."""
    declarations = list(_SELECTED_RESTORE_DECL.finditer(code))
    if len(declarations) != 1 or declarations[0]["frame"] != frame:
        return None
    return declarations[0]


def selected_restore_declarations(files):
    """file -> the declaration found there, for each architecture's file."""
    found = {path: selected_restore_declaration(code_skeleton(files.get(path, "")), frame)
             for path, frame in SELECTED_RESTORE_FRAMES.items()}
    return {path: row for path, row in found.items() if row}


def functions(text):
    """name -> (signature, body) with comments and literals blanked."""
    return dict(function_rows(text))


@per_file
def skeleton(text):
    """code_skeleton, once per file: two passes of this check read it."""
    return code_skeleton(text)


@per_file
def function_rows(text):
    code = skeleton(text)
    starts = [(m.start(), m.group(1)) for m in FUNCTION.finditer(code)]
    out = []
    for index, (start, name) in enumerate(starts):
        end = starts[index + 1][0] if index + 1 < len(starts) else len(code)
        chunk = code[start:end]
        brace = re.search(r"(?<!!)\{", chunk)
        split = brace.start() if brace else len(chunk)
        out.append((name, (chunk[:split], chunk[split:])))
    return tuple(out)


@per_file
def references(body):
    """Conservative names: a function value can be invoked through an alias."""
    return frozenset(IDENTIFIER.findall(body))


def callees(body, known):
    return references(body) & known


def acquire_names(acquire):
    return frozenset((acquire,) + ACQUIRE_ALIASES.get(acquire, ()))


def reach(start, graph):
    """Functions reachable from start (start itself only through a cycle)."""
    seen, todo = set(), list(graph.get(start, ()))
    while todo:
        name = todo.pop()
        if name in seen:
            continue
        seen.add(name)
        todo.extend(graph.get(name, ()))
    return seen


def holders_of(fns, acquire, token):
    issuers = acquire_names(acquire)
    return {name for name, (signature, body) in fns.items()
            if name not in issuers and
            (re.search(r"\b" + token + r"\b", signature) or
             references(body) & issuers)}


def problems_in(text, acquire, token, rule="leaf", sleepers=frozenset()):
    fns = functions(text)
    issuers = acquire_names(acquire)
    entries = {name for name, (_, body) in fns.items()
               if name not in issuers and references(body) & issuers}
    problems = []
    for entry in sorted(entries):
        if re.search(r"\b" + token + r"\b", fns[entry][0]):
            problems.append(f"{entry} acquires a slot while it is handed one")
    graph = {name: callees(body, set(fns))
             for name, (signature, body) in fns.items()}
    if rule == "leaf":
        for entry in sorted(entries):
            for name, (signature, body) in fns.items():
                if name == entry:
                    continue
                if entry in references(signature) | references(body):
                    problems.append(
                        f"{name} calls {entry}, an entry point that acquires "
                        "its own slot; pass the caller's slot to the "
                        "internal version instead")
    for holder in sorted(holders_of(fns, acquire, token)):
        if rule == "holders":
            for entry in sorted(reach(holder, graph) & entries):
                problems.append(
                    f"{holder} holds a {token} and reaches {entry}, an entry "
                    "point that acquires its own slot; pass the caller's "
                    "slot to the internal version instead")
        signature, body = fns[holder]
        held = (references(body) if re.search(r"\b" + token + r"\b", signature)
                else acquired_references(body, acquire))
        for callee in sorted(held):
            if callee in sleepers or SLEEP.match(callee):
                problems.append(
                    f"{holder} holds a {token} and calls {callee}, which "
                    "reaches a scheduler sleep; release the slot before "
                    "the wait")
    for name, (signature, _) in fns.items():
        if name in issuers:
            continue
        arrow = signature.find("->")
        if arrow >= 0 and re.search(r"\b" + token + r"\b", signature[arrow:]):
            problems.append(
                f"{name} returns a {token}; a slot must be released by the "
                "function that acquired it")
    return entries, problems


def sleepers_in(files):
    """Every kernel function from which a scheduler sleep is reachable."""
    fns = {}
    for path, text in files.items():
        if not path.startswith("kernel/"):
            continue
        for name, (signature, body) in functions(text).items():
            fns.setdefault(name, []).append(body)
    graph = {}
    for name, bodies in fns.items():
        called = set()
        for body in bodies:
            called |= references(body)
        graph[name] = set() if name in LOCK_SLEEPS else called
    sleeping = {name for name in graph if SLEEP.match(name)}
    if selected_restore_declarations(files):
        # Always run the full holder analysis for the only proposed wait entry.
        # The linked gate verifies the compiler-owned edge for this declaration.
        sleeping.add(SELECTED_RESTORE)
    sleeping |= {c for name, called in graph.items() for c in called
                 if SLEEP.match(c) and name not in LOCK_SLEEPS}
    changed = True
    while changed:
        changed = False
        for name, called in graph.items():
            if name not in sleeping and called & sleeping:
                sleeping.add(name)
                changed = True
    return sleeping


@per_file
def statements(body):
    """Semicolon statements and their exact containing brace stack.

    The input is already code_skeleton output. Parentheses and brackets
    keep an argument or array-type semicolon from ending a statement.
    This is only a recognizer for standalone acquire/release statements;
    unrecognized syntax never shortens a held interval.
    """
    blocks, begin, nested, out = [], 0, 0, []
    for match in re.finditer(r"[{}()\[\];]", body):
        char, at = match[0], match.start()
        if char in "([":
            nested += 1
        elif char in ")]":
            nested -= 1
        elif char == "{":
            blocks.append((at, nested))
            nested, begin = 0, at + 1
        elif char == "}":
            if blocks:
                _, nested = blocks.pop()
            begin = at + 1
        elif nested == 0:
            out.append((begin, at + 1, tuple(x[0] for x in blocks)))
            begin = at + 1
    return tuple(out)


@per_file
def acquired_references(body, acquire):
    """References while any locally acquired slot may still be live.

    Default to the old conservative tail for EVERY issuer reference. Only
    a direct, standalone let binding and its same-block explicit release
    shorten a tail. Shadowing/reassignment, conditional releases and helper
    consumption are deliberately not inferred. Borrowed holders bypass
    this helper and retain their whole-body rule.
    """
    issuers = acquire_names(acquire)
    names = "|".join(re.escape(name) for name in sorted(issuers))
    take = re.compile(r"\b(?:" + names + r")\b")
    binding = re.compile(
        r"\s*let\s+(?:mut\s+)?(\w+)\s*"
        r"(?::\s*\w+\s*\[[^{};=]*\]\s*)?=\s*(?:" + names + r")\s*\(")
    releases = [acquire.removesuffix("_acquire") + "_release"]
    if acquire == "ext2_slot_acquire":
        releases.append("ext2_name_slot_give")
    release = "|".join(map(re.escape, releases))
    rows = statements(body)
    held = set()
    for taken in take.finditer(body):
        end = len(body)
        for index, (start, stop, block) in enumerate(rows):
            if not start <= taken.start() < stop:
                continue
            statement = body[start:stop]
            bound = binding.match(statement)
            # Require the issuer at this occurrence, and a complete direct
            # call as the RHS, not a call buried in an argument/expression.
            if not bound or start + bound.end() <= taken.end():
                break
            prefix = statement[:bound.end()]
            if not re.search(r"\b" + re.escape(taken[0]) + r"\s*\($", prefix):
                break
            depth, close = 1, bound.end()
            while close < len(statement) and depth:
                depth += {"(": 1, ")": -1}.get(statement[close], 0)
                close += 1
            if depth or statement[close:].strip() != ";":
                break
            name = re.escape(bound[1])
            changed = re.compile(r"\blet\s+(?:mut\s+)?" + name + r"\b|"
                                 r"\b" + name + r"\s*(?:[+*/%&|^\-]|<<|>>)?=(?!=)")
            give = re.compile(r"\s*" + r"(?:" + release + r")" +
                              r"\s*\(\s*" + name + r"\s*\)\s*;\s*")
            change = changed.search(body, stop)
            for after_start, after_stop, after_block in rows[index + 1:]:
                if change and change.start() < after_stop:
                    break
                if after_block == block and give.fullmatch(
                        body[after_start:after_stop]):
                    end = after_stop
                    break
            break
        held |= references(body[taken.end():end])
    return frozenset(held)


def nesting_problems(files, sleepers=None):
    """Global slot returns and held intervals reaching forbidden boundaries."""
    if sleepers is None:
        sleepers = sleepers_in(files)
    fns = {}
    for path, text in files.items():
        if not path.startswith("kernel/") or "/tests/" in path:
            continue
        for name, (signature, body) in functions(text).items():
            fns.setdefault(name, []).append((signature, body))
    known = set(fns)
    graph = {name: set().union(*(references(body) for _, body in rows)) & known
             for name, rows in fns.items()}
    problems = []
    closure = {}

    def reached_from(name):
        if name not in closure:
            closure[name] = reach(name, graph)
        return closure[name]

    for _, acquire, token, _ in POOLS:
        issuers = acquire_names(acquire)
        for holder in sorted(fns):
            if holder in issuers:
                continue
            held_calls = set()
            for signature, body in fns[holder]:
                arrow = signature.find("->")
                if arrow >= 0 and re.search(r"\b" + token + r"\b",
                                             signature[arrow:]):
                    problems.append(
                        f"{holder} returns a {token}; a slot must be released by "
                        "the function that acquired it")
                # Substring first: this runs per function, per pool.
                if token in signature and re.search(r"\b" + token + r"\b",
                                                    signature):
                    held_calls |= references(body)
                elif any(name in body for name in issuers):
                    held_calls |= acquired_references(body, acquire)
            for callee in sorted(held_calls):
                if callee in sleepers or SLEEP.match(callee):
                    problems.append(
                        f"{holder} holds a {token} and calls {callee}, which "
                        "reaches a scheduler sleep; release the slot before "
                        "the wait")
            reached = set(held_calls)
            for callee in held_calls:
                reached |= reached_from(callee)
            for target in sorted(reached & set(RANK)):
                if RANK[target] > RANK[acquire]:
                    continue
                relation = ("the same pool" if RANK[target] == RANK[acquire]
                            and target in issuers else "outside it")
                problems.append(
                    f"{holder} holds a {token} and reaches {target}, which "
                    f"is {relation}; with more holders than cores that is a "
                    "deadlock (kernel/models/SlotPool.tla)")
    for token in INNER_GUARDS:
        for name, rows in sorted(fns.items()):
            if not any(re.search(r"\b" + token + r"\b", signature)
                       for signature, _ in rows):
                continue
            for target in sorted(reached_from(name) & set(RANK)):
                problems.append(f"{name} holds a {token} and reaches {target}; "
                                "that lock is inside every slot pool")
    return problems


def function_value_problems(files):
    """A protected function value may escape its source holder context.

    Tracking its name in a local graph is insufficient for a global or
    struct callback installed elsewhere. Refuse values of known transitive
    acquirers, sleepers and outer lockers, even a local nonholder alias:
    this source check does not prove nonescape. Direct nonholder calls
    remain supported. Integer-to-function casts and unknown external
    targets are not resolved by this check.
    """
    fns = {}
    for path, text in files.items():
        if path.startswith("kernel/") and "/tests/" not in path:
            for name, (_, body) in functions(text).items():
                fns.setdefault(name, []).append(body)
    boundaries = {name: {"a slot acquire"} for name in RANK}
    for acquire in MUTATION_TAKES:
        boundaries[acquire] = {"the ext2 mutation lock"}
    for name, bodies in fns.items():
        names = {name}
        for body in bodies:
            names |= references(body)
        for target in names:
            if SLEEP.match(target):
                boundaries[target] = {"a scheduler sleep"}
    declared = selected_restore_declarations(files)
    if declared:
        boundaries[SELECTED_RESTORE] = {"a scheduler sleep"}
        boundaries[SELECTED_HOOK] = {"a scheduler sleep"}
    known = set(fns) | set(boundaries)
    reverse = {}
    for name, bodies in fns.items():
        if name in LOCK_SLEEPS:
            continue
        for body in bodies:
            for callee in callees(body, known):
                reverse.setdefault(callee, set()).add(name)
    todo = list(boundaries)
    while todo:
        target = todo.pop()
        for caller in reverse.get(target, ()):
            kinds = boundaries.get(caller, set()) | boundaries[target]
            if kinds != boundaries.get(caller):
                boundaries[caller] = kinds
                todo.append(caller)
    problems = []
    for path, text in sorted(files.items()):
        code = skeleton(text)
        # A file that names no protected function has nothing to look at.
        if not any(name in boundaries or SLEEP.match(name)
                   for name in references(code)):
            continue
        selected = declared.get(path)
        for match in IDENTIFIER.finditer(code):
            if selected and match.start() in (
                    selected.start("entry"), selected.start("hook")):
                # These are the declaration and its compiler-generated call,
                # not Takibi function values. The linked gate binds this edge.
                continue
            name = match.group(0)
            kinds = boundaries.get(name)
            # Direct references to a scheduler boundary are protected even
            # when only its external declaration is present in these files.
            if kinds is None and SLEEP.match(name):
                kinds = {"a scheduler sleep"}
            if kinds and not DIRECT_ARGUMENTS.match(code, match.end()):
                line = code.count("\n", 0, match.start()) + 1
                problems.append(
                    f"{path}:{line}: {name} is used as a function value "
                    f"and reaches {' / '.join(sorted(kinds))}; "
                    "its holder context cannot "
                    "be established, so call it directly instead")
    return problems


def controls():
    declaration = f"""
exception_restore {SELECTED_RESTORE} {{
    frame: ExceptionFrame;
    after_switch: {SELECTED_HOOK};
}}
"""
    ingress = f"fn selected_call() {{ {SELECTED_RESTORE}(0); }}"
    fixture = {SELECTED_RESTORE_FILE: declaration, "kernel/entry.tkb": ingress}
    if nesting_problems(fixture) or function_value_problems(fixture):
        raise AssertionError("direct selected restore without a holder was refused")
    for _, _, token, _ in POOLS:
        held = f"fn held(slot: borrow {token}[0]) {{ selected_call(); }}"
        if not nesting_problems({**fixture, "kernel/held.tkb": held}):
            raise AssertionError(f"selected restore accepted with a live {token}")
    alias = f"fn alias() {{ let callback = {SELECTED_RESTORE}; }}"
    if not function_value_problems({**fixture, "kernel/alias.tkb": alias}):
        raise AssertionError("selected restore alias was accepted")
    extra = declaration + f"\nexception_restore alternate {{ after_switch: {SELECTED_HOOK}; }}"
    if not function_value_problems({**fixture, SELECTED_RESTORE_FILE: extra}):
        raise AssertionError("selected restore hook used by an alternate entry")
    riscv = "kernel/arch/riscv/kernel/user_entry.tkb"
    trap = declaration.replace("ExceptionFrame", "TrapFrame")
    if function_value_problems({**fixture, riscv: trap}):
        raise AssertionError("the riscv32 selected restore was refused")
    if not function_value_problems({**fixture, riscv: declaration}):
        raise AssertionError("a riscv32 restore of the arm64 frame was accepted")

    # Match the global nesting check's same-block held interval, including
    # a boot entry that sleeps before acquiring and after releasing a slot.
    before_after = ("fn boot() { kernel_process_block_wait(); "
                    "let s = exec_window_slot_acquire(); touch(); "
                    "exec_window_slot_release(s); kernel_process_block_wait(); }")
    _, errors = problems_in(before_after, "exec_window_slot_acquire", "ExecWindowSlot")
    if errors:
        raise AssertionError("released boot slot reported as held: " + str(errors))
    during = before_after.replace("touch();", "kernel_process_block_wait();")
    _, errors = problems_in(during, "exec_window_slot_acquire", "ExecWindowSlot")
    if not errors:
        raise AssertionError("sleep while the boot slot is held was accepted")
    name_slot = ("fn remove() { let s = ext2_name_slot_take(g); "
                 "ext2_name_slot_give(s); kernel_process_block_wait(); }")
    _, errors = problems_in(name_slot, "ext2_slot_acquire", "Ext2Slot", "holders")
    if errors:
        raise AssertionError("released namespace slot reported as held: " + str(errors))
    moved = name_slot.replace("ext2_name_slot_give(s); kernel_process_block_wait();",
                              "kernel_process_block_wait(); ext2_name_slot_give(s);")
    _, errors = problems_in(moved, "ext2_slot_acquire", "Ext2Slot", "holders")
    if not errors:
        raise AssertionError("sleep before namespace slot release was accepted")
    """The check must see the shapes it exists to catch."""
    for _, acquire, token, _ in POOLS:
        base = (f"private fn {acquire}() -> {token}[0] {{ }}\n"
                "fn op_a(x: usize) -> usize {\n"
                f"    let slot: {token}[0] = {acquire}();\n}}\n")
        cases = {
            "internal call of an entry":
                base + f"fn op_b(slot: borrow {token}[0]) {{ op_a(1); }}\n",
            "entry that holds a slot":
                f"fn op_c(slot: borrow {token}[0]) {{\n"
                f"    let s: {token}[0] = {acquire}();\n}}\n",
        }
        for label, text in cases.items():
            if not problems_in(text, acquire, token)[1]:
                print(f"ERROR slot-pool-entries: {token} control '{label}' "
                      "was not detected")
                sys.exit(1)
        if problems_in(base + "fn op_b() { } // op_a(1)\n", acquire, token)[1]:
            print("ERROR slot-pool-entries: a comment was reported as a call")
            sys.exit(1)
    acquire, token = "syscall_slot_acquire", "SyscallSlot"
    holder_base = (f"private fn {acquire}() -> {token}[0] {{ }}\n"
                   "fn op_a(x: usize) -> usize {\n"
                   f"    let slot: {token}[0] = {acquire}();\n"
                   "    op_a_with(slot);\n}\n"
                   f"fn op_a_with(slot: borrow {token}[0]) {{ }}\n"
                   "fn dispatch() { op_a(1); }\n")
    if problems_in(holder_base, acquire, token, "holders")[1]:
        print("ERROR slot-pool-entries: the dispatcher's call of an entry "
              "was reported, though it holds no slot")
        sys.exit(1)
    holder_cases = {
        "holder reaching an entry through a helper":
            holder_base + "fn helper() { op_a(2); }\n"
            f"fn op_b_with(slot: borrow {token}[0]) {{ helper(); }}\n",
        "holder calling a scheduler sleep":
            holder_base + f"fn op_c_with(slot: borrow {token}[0]) {{\n"
            "    kernel_process_block_wait4(1);\n}\n",
        "holder calling a function that sleeps":
            holder_base + f"fn op_d_with(slot: borrow {token}[0]) {{\n"
            "    deep_wait(1);\n}\n",
        "slot returned out of its function":
            holder_base + f"fn op_e() -> {token}[0] {{ }}\n",
    }
    for label, text in holder_cases.items():
        if not problems_in(text, acquire, token, "holders",
                           frozenset({"deep_wait"}))[1]:
            print(f"ERROR slot-pool-entries: control '{label}' was not "
                  "detected")
            sys.exit(1)
    if "deep_wait" not in sleepers_in({"kernel/x.tkb":
            "fn deep_wait(x: usize) { mid(x); }\n"
            "fn mid(x: usize) { kernel_process_block_net(x); }\n"}):
        print("ERROR slot-pool-entries: control 'transitive sleeper' was not "
              "detected")
        sys.exit(1)
    # #1586: the lock sleep is not followed; an event sleep beside it is.
    lock_sleep = sleepers_in({"kernel/x.tkb":
        "fn lock_wait(x: usize) { kernel_process_sleep_in_place(x); }\n"
        "fn kernel_process_sleep_in_place(x: usize) { kernel_process_block_to_idle(x); }\n"
        "fn event_wait(x: usize) { lock_wait(x); kernel_process_block_net(x); }\n"})
    if "lock_wait" in lock_sleep or "event_wait" not in lock_sleep:
        print("ERROR slot-pool-entries: control 'lock sleep is not an event "
              "wait' judged wrongly")
        sys.exit(1)
    outer = {
        "write holding a slot takes the mutation lock":
            "fn w(s: borrow SyscallSlot[0]) { h(); }\n"
            "fn h() { ext2_mutation_take(); }\n"
            "fn ext2_mutation_take() { }\n",
        "write holding a slot reaches the mkdirat lock":
            "fn w(s: borrow SyscallSlot[0]) { h(); }\n"
            "fn h() { ext2_mkdir_mutation_take(); }\n"
            "fn ext2_mkdir_mutation_take() { }\n",
        "inner holder takes the outer pool":
            "fn f(s: borrow Ext2Slot[0]) { process_image_slot_acquire(); }\n"
            "fn process_image_slot_acquire() { }\n",
        "lock guard holder takes a pool":
            "fn f(g: borrow BlockDeviceGuard[x]) { block_slot_acquire(); }\n"
            "fn block_slot_acquire() { }\n",
    }
    for label, text in outer.items():
        if not nesting_problems({"kernel/x.tkb": text}):
            print(f"ERROR slot-pool-entries: control '{label}' was not "
                  "detected")
            sys.exit(1)
    if nesting_problems({"kernel/x.tkb":
                         "fn w() { ext2_mutation_take();\n"
                         "    syscall_slot_acquire(); }\n"
                         "fn ext2_mutation_take() { }\n"
                         "fn syscall_slot_acquire() { }\n"}):
        print("ERROR slot-pool-entries: the lock before the slot was reported")
        sys.exit(1)
    if nesting_problems({"kernel/x.tkb":
                         "fn f(s: borrow SyscallSlot[0]) { ext2_slot_acquire(); }\n"
                         "fn ext2_slot_acquire() { }\n"}):
        print("ERROR slot-pool-entries: the outer-to-inner order was reported")
        sys.exit(1)


def main():
    controls()
    files = {}
    # Not kernel/build: the copies that the controls planted there are no part
    # of the kernel (#1686).
    for source in kernel_tree(ROOT) + sorted((ROOT / "linux_user").rglob("*.tkb")):
        files[str(source.relative_to(ROOT))] = source.read_text()
    missing = {name for name, path in MUTATION_TAKES.items()
               if name not in functions(files.get(path, ""))}
    if missing:
        print("ERROR slot-pool-entries: missing ext2 acquisition roots: " +
              ", ".join(sorted(missing)))
        sys.exit(1)
    sleepers = sleepers_in(files)
    if not any(SLEEP.match(name) for name in sleepers):
        print("ERROR slot-pool-entries: no kernel_process_block_* function "
              "found; the sleep rule sees nothing")
        sys.exit(1)
    total = 0
    for path, acquire, token, rule in POOLS:
        entries, problems = problems_in(files[path], acquire, token, rule,
                                        frozenset(sleepers))
        if not entries:
            print(f"ERROR slot-pool-entries: no function in {path} calls "
                  f"{acquire}; the check sees nothing")
            sys.exit(1)
        if problems:
            for problem in problems:
                print(f"ERROR slot-pool-entries: {problem}")
            sys.exit(1)
        total += len(entries)
    nesting = nesting_problems(files, sleepers)
    if nesting:
        for problem in nesting:
            print(f"ERROR slot-pool-entries: {problem}")
        sys.exit(1)
    escaped = function_value_problems(files)
    if escaped:
        for problem in escaped:
            print(f"ERROR slot-pool-entries: {problem}")
        sys.exit(1)
    report_pass("slot-pool-entries",
                f"{total} entry points across {len(POOLS)} slot pools acquire "
                "a slot, no slot holder reaches another entry point or any of "
                f"{len(sleepers)} functions that reach a scheduler sleep, and "
                "no slot is returned or protected function captured as a "
                f"value ({len(files)} files scanned, twenty-seven "
                "controls)",
                entries=total, files=len(files), sleepers=len(sleepers))


if __name__ == "__main__":
    main()
