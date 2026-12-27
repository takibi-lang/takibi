#!/usr/bin/env python3
"""Compile-only riscv32 checks of the kernel (GitHub issue #1550, RISC-V #50).

standalone <takibi>
    Each arch-neutral kernel source in SOURCES compiles alone for
    riscv32-unknown-none-elf to an ELF32 EM_RISCV object. The list grows as
    #1552's 32-bit-clean issues land.

kernel-ptr32 <inventory.tsv> -- <takibi command ...>
    The kernel image roots import kernel/arch/arm64 and do not compile for
    riscv32 yet, so the maintained aarch64 kernel compile is type-checked
    with --internal-check-pointer-bits 32 (decision D5, #1550) and
    --internal-no-object (#1583: every check runs, no object is emitted). Its
    diagnostics must equal the pinned inventory, compared as (file, message)
    pairs so unrelated line shifts do not churn it. A new diagnostic fails
    (a 64-bit assumption was added); an inventory row the compiler no longer
    reports fails too, so a fix must shrink the inventory in the same change.

kernel-ptr32 <inventory.tsv> --shared <qemu.tsv> --embed-placeholder <path> -- <cmd>
    GitHub issue #1583: the RPi5 image root, type-checked the same way. Its
    inventory pins only the diagnostics the QEMU root does not report, one
    row per diagnostic with an owner column (an open #1552 follow-up issue,
    or "arm64-only: <reason>" for code that will never build for riscv32).
    Rows of the --shared QEMU inventory are tolerated when reported and
    are enforced by the QEMU run. The RPi5 root embeds the generated
    kernel/build/user/ext2.tkz, whose length alone the type-checker reads,
    so the compile runs in a temporary tree of symlinks to this checkout
    with a fixed-size placeholder at that path: the check reads tracked
    files only and never builds or touches the real image.

ptr32-obligations <facts-dir> <inventory.tsv> -- <takibi command ...>
    GitHub issue #1552: the same ptr32 compile with --facts, then z3 replays
    every range obligation it wrote (scripts/buildcheck_range_obligations.py),
    so a bound the checker accepted at 32 bits is proved at 32 bits. Any
    sat, unknown or missing obligation fails, except the pinned shrink-only
    rows of the inventory, each of which must still be refuted. Runs in
    modelcheck (needs z3).

ptr32-obligations-control <takibi>
    Compile a store whose intermediate fits at 64 bits but wraps at 32; the
    64-bit compile's no-wrap obligation must be unsat, and the same
    obligation with its bound planted at 2^32 must be refuted (sat), so a
    32-bit checker that accepted the store with the 64-bit bound is caught.

Both ptr32 forms pass --internal-report-phase and name the compile phase
the compiler says it reached (parse, lower, type-check, policy,
unused-check, facts, forbid-unsafe, codegen, emit, done; GitHub issue
#1588), so a step that advances or regresses a phase is visible in the
pass and fail lines. A missing or repeated phase line fails.

arch-riscv <takibi>
    GitHub issue #1841 (decision D1): each root in ARCH_ROOTS compiles with
    --arch-dir kernel/arch/riscv, so its `kernel/arch/@/` closure comes from
    the riscv tree, and must reach phase done (no object is emitted; unused
    functions allowed, since a root is a closure, not an image). Each
    #1841 slice appends the root its arch files make compile. CORE_SET,
    which does not compile yet, may report only the diagnostics pinned in
    CORE_UNDEFINED and CORE_DIAGNOSTICS, and none in a riscv arch file. Every
    .S file in ARCH_ASM assembles with llvm-mc. Controls: in a symlink tree
    that lacks one arch file of the newest root, the compile must fail with
    a diagnostic naming that file (not an uncaught exception); a type error
    planted in a core file is refused.
    The `riscv stub:` markers under kernel/arch/riscv must equal ARCH_STUBS
    (each naming the issue that removes it), and neither the Makefile nor a
    scripts/run_riscv32_*.py runner may name a stub's file, so no running
    riscv lane links a stub (#1841 slice 2, D5).

phase-control <takibi>
    GitHub issue #1588: programs that stop at parse, type-check and
    unused-check, and one that compiles, each report that phase; without
    --internal-report-phase no phase line is printed.

--controls
    Plant a new diagnostic and drop a pinned one; both must be refused. For
    the RPi5 form, an unpinned RPi5-only diagnostic and an ownerless row are
    refused, and a reported shared QEMU row is accepted.
"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter

from pass_line import CaseCount, report_pass
import buildcheck_range_obligations as range_obligations

TRIPLE = "riscv32-unknown-none-elf"
EM_RISCV = 243

SOURCES = [
    "kernel/lib/atomic_enum.tkb",
    "kernel/lib/atomic_word.tkb",
    "kernel/lib/diagnostic_event_ids.tkb",
    "kernel/lib/execution_model.tkb",
    "kernel/benchmarks/service_space/fd_layout.tkb",
    "kernel/tests/ext2/httpd_elf_shapes.tkb",
    "kernel/fs/elf32.tkb",
    "kernel/lib/user_abi.tkb",
    "kernel/lib/user_abi_layout.tkb",
    "kernel/lib/user_abi_words.tkb",
    "kernel/lib/syscall_number_rv32.tkb",
]

# GitHub issue #1563: a library source whose callers are not yet in any
# riscv32 image names the functions that stand for those callers, so the
# unused-function check still runs on the rest of it.
ENTRIES = {
    "kernel/fs/elf32.tkb": ["kernel_elf32_header_copy",
                            "kernel_elf32_program_header_copy"],
    "kernel/lib/user_abi.tkb": ["user_abi_word_bytes"],
    "kernel/lib/user_abi_layout.tkb": [
        "user_abi_timespec_bytes", "user_abi_timespec_seconds_offset",
        "user_abi_timespec_nanoseconds_offset",
        "user_abi_timespec_nanoseconds_bytes",
        "user_abi_sigaction_flags_offset", "user_abi_sigaction_bytes",
        "user_abi_sigaction_has_restorer", "user_abi_sigaction_restorer_offset",
        "user_abi_itimerval_bytes", "user_abi_stack_bytes",
        "user_abi_stack_flags_offset", "user_abi_stack_size_offset",
        "user_abi_fd_set_bytes",
        "user_abi_siginfo_pid_offset", "user_abi_rusage_bytes",
        "user_abi_waits_by_waitid", "user_abi_stats_by_statx",
        "user_abi_elf_program_header_bytes", "user_abi_u64_argument",
        "user_abi_seek_arguments", "user_abi_seek_writes_result",
        "user_abi_file_position",
        "user_abi_mmap_offset", "user_abi_sysinfo_bytes", "user_abi_statfs_bytes",
        "user_abi_statfs_counts_offset", "user_abi_statfs_name_offset",
        "user_abi_statfs_buffer", "user_abi_open_largefile", "user_abi_fcntl_locks",
    ],
    "kernel/lib/syscall_number_rv32.tkb": ["syscall_number_rv32"],
    "kernel/lib/user_abi_words.tkb": [
        "user_abi_store_word", "user_abi_load_word", "user_abi_iovec_bytes",
        "user_abi_iovec_base_offset", "user_abi_iovec_length_offset",
    ],
}

DIAG = re.compile(r'^File "([^"#]+)[^"]*", line \d+, character \d+: (.*)$')


def elf32_riscv(path):
    with open(path, "rb") as f:
        head = f.read(20)
    if len(head) < 20 or head[:4] != b"\x7fELF":
        return "not an ELF file"
    if head[4] != 1:
        return "ELF class %d, expected ELFCLASS32" % head[4]
    machine = int.from_bytes(head[18:20], "little")
    if machine != EM_RISCV:
        return "e_machine %d, expected EM_RISCV (%d)" % (machine, EM_RISCV)
    return None


def standalone(takibi):
    failures = []
    with tempfile.TemporaryDirectory(prefix="riscv32-compile-") as tmp:
        for i, src in enumerate(SOURCES):
            out = os.path.join(tmp, "%d.o" % i)
            proc = subprocess.run(
                [takibi, src, "--target", TRIPLE, "--regions", "-o", out]
                + [arg for name in ENTRIES.get(src, [])
                   for arg in ("--external-entry", name)],
                capture_output=True, text=True)
            if proc.returncode != 0:
                first = (proc.stderr or proc.stdout).strip().splitlines()
                failures.append("%s: exit %d: %s" % (
                    src, proc.returncode, first[0] if first else ""))
                continue
            bad = elf32_riscv(out)
            if bad:
                failures.append("%s: %s" % (src, bad))
    for line in failures:
        print("FAIL riscv32-compile: " + line, file=sys.stderr)
    if failures:
        return 1
    report_pass("riscv32-compile",
                "%d kernel source(s) compile for %s to ELF32 RISC-V objects"
                % (len(SOURCES), TRIPLE), sources=len(SOURCES))
    return 0


OWNERS = ("#1559", "#1560", "#1561", "#1562", "#1566")
PLACEHOLDER_BYTES = 4096


def owner_error(owner):
    """Return why an RPi5 inventory owner is malformed, or None."""
    if owner in OWNERS:
        return None
    if owner.startswith("arm64-only: ") and owner[len("arm64-only: "):].strip():
        return None
    return ("owner %r is not one of %s or 'arm64-only: <reason>'"
            % (owner, ", ".join(OWNERS)))


def parse_inventory(lines, owned=False):
    """(src, msg) Counter, plus the malformed-row errors when owned."""
    rows = Counter()
    errors = []
    for n, line in enumerate(lines, 1):
        line = line.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        if owned:
            parts = line.split("\t")
            if len(parts) != 3:
                errors.append("line %d: expected file<TAB>message<TAB>owner"
                              % n)
                continue
            bad = owner_error(parts[2])
            if bad:
                errors.append("line %d: %s" % (n, bad))
            rows[(parts[0], parts[1])] += 1
        else:
            src, msg = line.split("\t", 1)
            rows[(src, msg)] += 1
    return rows, errors


def read_inventory(path, owned=False):
    with open(path) as f:
        return parse_inventory(f.readlines(), owned)


def parse_diagnostics(text):
    return Counter((m.group(1), m.group(2))
                   for m in map(DIAG.match, text.splitlines()) if m)


PHASE = re.compile(r'^takibi-phase: (\S+)$')
PHASES = ("parse", "lower", "type-check", "policy", "unused-check", "facts",
          "forbid-unsafe", "codegen", "emit", "done")


def compile_phase(text):
    """GitHub issue #1588: (phase, None) from the compiler's single
    --internal-report-phase line, or (None, why) when it is missing,
    repeated or names an unknown phase."""
    found = [m.group(1) for m in map(PHASE.match, text.splitlines()) if m]
    if len(found) != 1:
        return None, ("expected one 'takibi-phase:' line from "
                      "--internal-report-phase, found %d" % len(found))
    if found[0] not in PHASES:
        return None, "unknown compile phase %r" % found[0]
    return found[0], None


def compare(pinned, seen, exit_code, shared=None):
    """Return the failure lines; empty when seen matches pinned.

    shared rows (another root's inventory) are accepted when reported and
    not required when absent: that root's own run enforces them."""
    if shared:
        pinned = pinned + (seen & shared)
    out = []
    for (src, msg), n in sorted((seen - pinned).items()):
        out.append("new 32-bit diagnostic (x%d) %s: %s" % (n, src, msg))
    for (src, msg), n in sorted((pinned - seen).items()):
        out.append("pinned diagnostic no longer reported (x%d) %s: %s -- "
                   "remove it from the inventory" % (n, src, msg))
    if pinned and exit_code == 0:
        out.append("compile succeeded although the inventory is not empty")
    if not pinned and exit_code != 0:
        out.append("compile failed (exit %d) with no pinned diagnostic"
                   % exit_code)
    return out


def placeholder_tree(tmp, placeholder):
    """A tree of symlinks to this checkout's entries, with a fixed-size
    placeholder file at the relative path placeholder. Return its root."""
    root = os.path.join(tmp, "tree")
    os.mkdir(root)
    real = os.getcwd()
    parts = os.path.normpath(placeholder).split(os.sep)
    for depth in range(len(parts)):
        here = os.path.join(real, *parts[:depth])
        dst = os.path.join(root, *parts[:depth])
        for name in (os.listdir(here) if os.path.isdir(here) else []):
            if name != parts[depth]:
                os.symlink(os.path.join(here, name), os.path.join(dst, name))
        if depth + 1 < len(parts):
            os.mkdir(os.path.join(dst, parts[depth]))
    with open(os.path.join(root, placeholder), "wb") as f:
        f.write(bytes(PLACEHOLDER_BYTES))
    return root


def kernel_ptr32(inventory, cmd, shared_path=None, placeholder=None):
    owned = shared_path is not None
    pinned, errors = read_inventory(inventory, owned)
    shared = read_inventory(shared_path)[0] if owned else None
    for line in errors:
        print("FAIL riscv32-ptr32: %s %s" % (inventory, line), file=sys.stderr)
    if errors:
        return 1
    with tempfile.TemporaryDirectory(prefix="riscv32-ptr32-") as tmp:
        cwd = placeholder_tree(tmp, placeholder) if placeholder else None
        proc = subprocess.run(
            cmd + ["--internal-check-pointer-bits", "32",
                   "--internal-no-object", "--internal-report-phase"],
            capture_output=True, text=True, cwd=cwd)
    output = proc.stdout + "\n" + proc.stderr
    seen = parse_diagnostics(output)
    failures = compare(pinned, seen, proc.returncode, shared)
    phase, bad_phase = compile_phase(output)
    if bad_phase:
        failures.append(bad_phase)
    elif failures:
        print("riscv32-ptr32: %s: the compile reached phase %s (exit %d)"
              % (inventory, phase, proc.returncode), file=sys.stderr)
    for line in failures:
        print("FAIL riscv32-ptr32: " + line, file=sys.stderr)
    if failures:
        return 1
    report_pass("riscv32-ptr32",
                "the aarch64 kernel type-checked with 32-bit usize reports "
                "exactly the %d pinned diagnostic(s) in %s%s, stopping at "
                "phase %s"
                % (sum(pinned.values()), inventory,
                   " plus %d shared with %s" % (sum((seen & shared).values()),
                                                shared_path) if owned else "",
                   phase),
                compiler_output_lines=len(output.strip().splitlines()))
    return 0


def controls():
    cases = CaseCount()
    base = Counter({("kernel/kernel/pipe.tkb", "m1"): 1,
                    ("kernel/kernel/pipe.tkb", "m2"): 1})
    text = ('File "kernel/kernel/pipe.tkb", line 1, character 2: m1\n'
            'File "kernel/kernel/pipe.tkb", line 9, character 3: m2\n'
            'PASS other-policy: noise\n')

    def expect(name, pinned, out, code, refused):
        cases.note()
        got = bool(compare(pinned, parse_diagnostics(out), code))
        if got != refused:
            print("FAIL riscv32-ptr32 control %s: refused=%s, expected %s"
                  % (name, got, refused), file=sys.stderr)
            sys.exit(1)

    expect("match", base, text, 1, False)
    expect("line shift", base, text.replace("line 9", "line 12"), 1, False)
    expect("planted new", base,
           text + 'File "kernel/mm/page.tkb", line 4, character 1: m3\n',
           1, True)
    expect("dropped pinned", base, text.split("\n", 1)[1], 1, True)
    expect("compile passed", base, text, 0, True)
    expect("empty inventory clean", Counter(), "", 0, False)

    # GitHub issue #1583: the RPi5 root against its own owned inventory.
    def expect_rpi5(name, pinned, out, code, refused):
        cases.note()
        got = bool(compare(pinned, parse_diagnostics(out), code, base))
        if got != refused:
            print("FAIL riscv32-ptr32 rpi5 control %s: refused=%s, expected %s"
                  % (name, got, refused), file=sys.stderr)
            sys.exit(1)

    rpi5_only = ('File "kernel/platform/rpi5/pcie.tkb", line 7, '
                 'character 1: m4\n')
    expect_rpi5("shared rows reported", Counter(), text, 1, False)
    expect_rpi5("shared rows absent", Counter(), "", 0, False)
    expect_rpi5("planted unpinned rpi5-only", Counter(), text + rpi5_only,
                1, True)
    expect_rpi5("pinned rpi5-only", Counter(
        {("kernel/platform/rpi5/pcie.tkb", "m4"): 1}), text + rpi5_only,
        1, False)
    expect_rpi5("dropped rpi5-only", Counter(
        {("kernel/platform/rpi5/pcie.tkb", "m4"): 1}), text, 1, True)
    for name, row, ok in [
            ("owned", "a.tkb\tm\t#1561", True),
            ("by design", "a.tkb\tm\tarm64-only: PCIe above 4 GiB", True),
            ("ownerless", "a.tkb\tm", False),
            ("unknown owner", "a.tkb\tm\t#9999", False),
            ("empty reason", "a.tkb\tm\tarm64-only: ", False)]:
        cases.note()
        if (not parse_inventory([row], owned=True)[1]) != ok:
            print("FAIL riscv32-ptr32 rpi5 control owner %s" % name,
                  file=sys.stderr)
            sys.exit(1)
    # #1558 with #1552: the obligation lane accepts a failing ptr32
    # compile only with exactly the pinned diagnostics.
    with tempfile.TemporaryDirectory(prefix="riscv32-ptr32-known-") as tmp:
        known = os.path.join(tmp, "known.tsv")
        diag = text.splitlines()[0] + "\n"
        with open(known, "w") as f:
            f.write("kernel/kernel/pipe.tkb\tm1\n")
        planted = ('File "kernel/x.tkb", line 1, character 1: planted\n')
        for name, out, code, ok, path in [
                ("pinned only", diag, 1, True, known),
                ("planted unpinned", diag + planted, 1, False, known),
                ("pinned absent", planted, 1, False, known),
                ("no known inventory", diag, 1, False, None),
                ("unparsed failure", "boom\n", 1, False, known),
                ("clean compile", "", 0, True, None)]:
            cases.note()
            proc = subprocess.CompletedProcess([], code, out, "")
            with open(os.devnull, "w") as quiet:
                saved, sys.stdout = sys.stdout, quiet
                try:
                    got = not known_diagnostics(proc, path)
                finally:
                    sys.stdout = saved
            if got != ok:
                print("FAIL riscv32-ptr32-obligations known control %s" % name,
                      file=sys.stderr)
                sys.exit(1)
    # #1588: the phase comes from exactly one compiler line.
    for name, out, want in [
            ("reported", text + "takibi-phase: unused-check\n",
             "unused-check"),
            ("missing", text, None),
            ("repeated", "takibi-phase: parse\ntakibi-phase: done\n", None),
            ("unknown", "takibi-phase: linking\n", None),
            ("message text only", 'File "a.tkb", line 1, character 1: '
             "takibi-phase: done\n", None)]:
        cases.note()
        if compile_phase(out)[0] != want:
            print("FAIL riscv32-ptr32 phase control %s" % name,
                  file=sys.stderr)
            sys.exit(1)
    report_pass("riscv32-ptr32-controls",
                "planted, dropped and passing-compile inventories are "
                "refused, and unpinned RPi5-only or ownerless rows, and a "
                "missing, repeated or unknown compile phase",
                cases=cases.ran)
    return 0


REPLAY = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "buildcheck_range_obligations.py")
# The interval checker cannot prove this store at any width (amount is
# unbounded; the guard relates two variables), so the affine path decides it
# and writes the nowrap-add obligation for `length + 4294967290`. A fixture
# the interval checker proves (an `amount < 16` guard) never reaches the
# affine path and writes no nowrap obligation.
WRAP_AT_32 = """struct Cursor { length: {0..<17 as usize}; }
fn shift(cursor: borrow &mut Cursor, amount: usize) {
  let length = cursor.length;
  if (amount > length) { return; }
  cursor.length = ((length + 4294967290) - amount) - 4294967290;
}
"""
BOUND_64 = "18446744073709551616"


def known_diagnostics(proc, known_path):
    """GitHub issue #1558 (with #1552): the ptr32 compile type-checks every
    function and writes the range obligations of those that check, so a
    failing compile still has obligations to replay. It may fail only with
    exactly the diagnostics pinned in the kernel-ptr32 inventory (the lane
    that owns them); each is named here, and any other failure, an
    unpinned diagnostic or a pinned one no longer reported stops the lane.
    Return the failure lines, empty when the compile is acceptable."""
    if proc.returncode == 0:
        return []
    if known_path is None:
        return ["the ptr32 compile failed (exit %d)" % proc.returncode]
    pinned, errors = read_inventory(known_path)
    if errors:
        return ["%s %s" % (known_path, line) for line in errors]
    output = proc.stdout + "\n" + proc.stderr
    seen = parse_diagnostics(output)
    if not seen:
        return ["the ptr32 compile failed (exit %d) with no parsed "
                "diagnostic" % proc.returncode]
    failures = compare(pinned, seen, proc.returncode)
    if not failures:
        for (path, message), count in sorted(seen.items()):
            print("riscv32-ptr32-obligations: known ptr32 diagnostic (x%d) "
                  "%s: %s" % (count, path, message))
    return failures


def ptr32_obligations(facts, inventory, cmd, known_path=None):
    if os.path.exists(facts):
        shutil.rmtree(facts)
    os.makedirs(facts)
    proc = subprocess.run(
        cmd + ["--internal-check-pointer-bits", "32", "--facts", facts,
               "-o", os.path.join(facts, "main.o"), "--internal-report-phase"],
        capture_output=True, text=True)
    failures = known_diagnostics(proc, known_path)
    phase, bad_phase = compile_phase(proc.stdout + "\n" + proc.stderr)
    if bad_phase:
        failures.append(bad_phase)
    else:
        print("riscv32-ptr32-obligations: the compile reached phase %s "
              "(exit %d)" % (phase, proc.returncode))
    if failures:
        print(proc.stdout + proc.stderr, file=sys.stderr)
        for line in failures:
            print("FAIL riscv32-ptr32-obligations: " + line, file=sys.stderr)
        return 1
    return replay_with_inventory(os.path.join(facts, "rangeobl"), inventory)


def read_obligation_inventory(path):
    pinned = set()
    with open(path) as f:
        for line in f:
            if line.startswith("#") or not line.strip():
                continue
            rule, claim, owner = line.rstrip("\n").split("\t")
            if not owner.startswith("#"):
                raise ValueError("%s: row without an owning issue: %r"
                                 % (path, line))
            pinned.add((rule, claim))
    return pinned


def obligation_key(text):
    fields = dict(line[2:].split(": ", 1) for line in text.splitlines()
                  if line.startswith(("; rule: ", "; claim: ")))
    return fields.get("rule"), fields.get("claim")


def replay_with_inventory(rangeobl, inventory):
    """Replay every obligation but the pinned ones with z3, then require
    each pinned one to be refuted on its own, so a fix fails until its row
    is removed (shrink-only)."""
    pinned = read_obligation_inventory(inventory)
    held = {}
    with tempfile.TemporaryDirectory(prefix="riscv32-ptr32-pinned-") as tmp:
        for name in sorted(os.listdir(rangeobl)):
            path = os.path.join(rangeobl, name)
            with open(path) as f:
                key = obligation_key(f.read())
            if key in pinned:
                held.setdefault(key, []).append(name)
                shutil.move(path, os.path.join(tmp, name))
        status = subprocess.run([sys.executable, REPLAY, rangeobl]).returncode
        for key in sorted(pinned):
            if key not in held:
                print("FAIL riscv32-ptr32-obligations: pinned %s %r is no "
                      "longer written; remove it from %s" % (key + (inventory,)),
                      file=sys.stderr)
                status = 1
                continue
            for name in held[key]:
                code, out = replay_one(os.path.join(tmp, "one-" + name), name,
                                       open(os.path.join(tmp, name)).read())
                if code == 0:
                    print("FAIL riscv32-ptr32-obligations: pinned %s %r is "
                          "now proved; remove it from %s"
                          % (key + (inventory,)), file=sys.stderr)
                    status = 1
    if status == 0:
        print("riscv32-ptr32-obligations: %d obligation(s) pinned in %s "
              "(refuted at 32 bits, owned by their issues)"
              % (len(pinned), inventory))
    return status


def replay_one(directory, name, text):
    os.makedirs(directory)
    with open(os.path.join(directory, name), "w") as f:
        f.write(text)
    proc = subprocess.run([sys.executable, REPLAY, directory],
                          capture_output=True, text=True)
    return proc.returncode, proc.stdout + proc.stderr


def ptr32_obligations_control(takibi):
    cases = CaseCount()
    with tempfile.TemporaryDirectory(prefix="riscv32-ptr32-obl-") as tmp:
        src = os.path.join(tmp, "wrap.tkb")
        with open(src, "w") as f:
            f.write(WRAP_AT_32)
        refused = subprocess.run(
            [takibi, src, "--regions", "--internal-allow-unused",
             "--internal-check-pointer-bits", "32",
             "-o", os.path.join(tmp, "w32.o")],
            capture_output=True, text=True)
        cases.note()
        if refused.returncode == 0:
            print("FAIL riscv32-ptr32-obligations control: the 32-bit "
                  "checker accepted a store that wraps at 32 bits",
                  file=sys.stderr)
            return 1
        facts = os.path.join(tmp, "facts")
        proc = subprocess.run(
            [takibi, src, "--regions", "--internal-allow-unused",
             "--target", "aarch64-none-elf", "--facts", facts,
             "-o", os.path.join(tmp, "w64.o")],
            capture_output=True, text=True)
        if proc.returncode != 0:
            print(proc.stdout + proc.stderr, file=sys.stderr)
            print("FAIL riscv32-ptr32-obligations control: the 64-bit "
                  "compile refused the store", file=sys.stderr)
            return 1
        rangeobl = os.path.join(facts, "rangeobl")
        adds = []
        for name in sorted(os.listdir(rangeobl)):
            with open(os.path.join(rangeobl, name)) as f:
                text = f.read()
            if "; rule: nowrap-add" in text and BOUND_64 in text:
                adds.append((name, text))
        if not adds:
            rules = sorted({line.strip() for name in os.listdir(rangeobl)
                            for line in open(os.path.join(rangeobl, name))
                            if line.startswith("; rule:")})
            print("FAIL riscv32-ptr32-obligations control: no 64-bit "
                  "nowrap-add obligation in %s (rules seen: %s; compiler "
                  "output: %s)" % (rangeobl, rules,
                                   (proc.stdout + proc.stderr).strip()),
                  file=sys.stderr)
            return 1
        name, text = adds[0]
        code, out = replay_one(os.path.join(tmp, "honest"), name, text)
        cases.note()
        if code != 0:
            print(out, file=sys.stderr)
            print("FAIL riscv32-ptr32-obligations control: the honest "
                  "64-bit obligation was not proved", file=sys.stderr)
            return 1
        # The replay names each file by the MD5 of its body, so the
        # planted copy is renamed to its own digest; otherwise it fails as
        # a corrupt file instead of being refuted by z3.
        planted = text.replace(BOUND_64, str(1 << 32))
        digest = hashlib.md5(range_obligations.split(planted)[1]
                             .encode()).hexdigest()
        code, out = replay_one(os.path.join(tmp, "planted"),
                               digest + ".smt2", planted)
        cases.note()
        if code == 0 or "sat" not in out:
            print(out, file=sys.stderr)
            print("FAIL riscv32-ptr32-obligations control: the planted "
                  "32-bit bound was not refuted", file=sys.stderr)
            return 1
    report_pass("riscv32-ptr32-obligations-control",
                "a store that wraps at 32 bits is refused by the 32-bit "
                "checker, and its 64-bit no-wrap obligation planted at "
                "2^32 is refuted by z3", cases=cases.ran)
    return 0


PHASE_PROGRAMS = [
    ("parse", "fn main( -> i32 {}\n", []),
    ("type-check", "fn main() -> i32 { return true; }\n", []),
    ("unused-check", "fn f() -> i32 { return 1; }\n"
     "fn main() -> i32 { return 0; }\n", ["--external-entry", "main"]),
    ("done", "fn main() -> i32 { return 0; }\n", ["--external-entry", "main"]),
]


ARCH_DIR = "kernel/arch/riscv"

# (root files, the riscv arch file the slice added that the control
# removes). In #1841 slice order; append, do not reorder. A root is the
# neutral file(s) a slice makes compile, with the arch file that defines what
# a platform would otherwise supply (cpu_id) when no neutral root reaches it.
# The compile allows unused functions: a root is a library closure, not an
# image with entry points.
ARCH_ROOTS = [
    (["kernel/mm/user_access.tkb"],
     "kernel/arch/riscv/kernel/user_access_extern.tkb"),
    (["kernel/arch/riscv/kernel/user_abi_current.tkb"],
     "kernel/arch/riscv/kernel/user_abi_current.tkb"),
    (["kernel/kernel/cpu_authority.tkb", "kernel/arch/riscv/boot/cpu.tkb"],
     "kernel/arch/riscv/kernel/cpu_stop_extern.tkb"),
    (["kernel/arch/riscv/mm/user_pte.tkb", "kernel/arch/riscv/mm/user_fault.tkb"],
     "kernel/arch/riscv/arch.tkb"),
    # Slice 4: the two operations kernel/mm/asid.tkb calls. asid.tkb itself
    # joins once its closure (pool_lock, profile_session) compiles (slice 6).
    # Slice 5c: the user walk, with the platform layout that places it.
    # Slice 15: the kernel identity, a root's fixed part and the root
    # register, which riscv32-kernel-qemu also boots on.
    (["kernel/platform/soc_i9/mmu_layout.tkb", "kernel/arch/riscv/mm/mmu.tkb"],
     "kernel/arch/riscv/mm/mmu.tkb"),
    # Slice 6 (D5): the interfaces riscv answers "unsupported" or "nothing
    # to check" for.
    (["kernel/arch/riscv/kernel/pmu_extern.tkb",
      "kernel/arch/riscv/kernel/caller_frame_extern.tkb",
      "kernel/arch/riscv/kernel/cache_geometry.tkb",
      "kernel/arch/riscv/kernel/cache_geometry_extern.tkb"],
     "kernel/arch/riscv/kernel/pmu_extern.tkb"),
    # Slice 6: the counter interface names. The platform's rate and tick
    # (soc_i9/timer.tkb) need boot_prologue's unwritten-BootOnce stop, so
    # they compile in CORE_SET. cpu_id is boot/cpu.tkb's (slice 2).
    (["kernel/arch/riscv/kernel/timer.tkb"],
     "kernel/arch/riscv/kernel/timer.tkb"),
    # #1601 step 1: the D35-1 two-word head, with no general store;
    # #1841 slice 6b/6c: the sequence-locked AtomicU64Cell.
    (["kernel/arch/riscv/kernel/atomic_u64.tkb"],
     "kernel/arch/riscv/kernel/atomic_u64.tkb"),
    # GitHub issue #1844 slice 3: the DDB printers over the riscv debug
    # UART (ns16550). Their closure holds an IoHandle, so this root
    # compiles with --regions (ARCH_ROOT_REGIONS). The riscv exception
    # evidence that uses them is linked by riscv32-kernel-qemu.
    (["kernel/kernel/ddb_output.tkb"],
     "kernel/arch/riscv/kernel/debug_uart.tkb"),
    # Slice 24: the rv32 numbers onto the dispatcher's.
    (["kernel/arch/riscv/kernel/syscall_number.tkb"],
     "kernel/arch/riscv/kernel/syscall_number.tkb"),
    # #1711: how many blocks kernel/drivers/block/block_store.tkb keeps, none
    # here. The store itself is in CORE_SET, behind the block device's lock.
    (["kernel/arch/riscv/kernel/block_store_size.tkb"],
     "kernel/arch/riscv/kernel/block_store_size.tkb"),
]
# Roots whose closure uses region built-ins (IoHandle), compiled with
# --regions and the harness's +m,+a as the kernel images are (the region
# boot-phase token's atomics need A).
ARCH_ROOT_REGIONS = {"kernel/kernel/ddb_output.tkb"}


def arch_root_extra(root):
    return (["--regions", "--features", "+m,+a"]
            if ARCH_ROOT_REGIONS & set(root) else [])


ARCH_ASM = ["kernel/arch/riscv/kernel/user_access.S",
            "kernel/arch/riscv/kernel/cpu_stop.S",
            "kernel/arch/riscv/kernel/caller_frame.S",
            "kernel/arch/riscv/kernel/el1_preempt_spin.S",
            "kernel/arch/riscv/kernel/user_entry.S",
            "kernel/arch/riscv/kernel/user_sigreturn.S"]

# Coordinator decisions D5 and the #1841 slice 2 exception: every
# `riscv stub:` marker under kernel/arch/riscv, with the issue that removes
# it. A stub may not be linked by a running riscv lane, so no riscv runner
# script or the Makefile may name a stub's file.
# GitHub issue #1841 slice 6: the neutral mm/process core. No neutral
# file is a root on its own -- the kernel type-checks only as a whole
# (#1860) -- so the core is a measured file set: address_space and
# process, the files whose names they use without `use` (fd_table,
# process_image, boot_prologue, profile_session, production_workload),
# and the soc_i9 layout. Until it compiles, CORE_FRONTIER pins how far
# it gets: the phase it stops at and a substring of its first
# diagnostic. A slice that moves the frontier updates it in the same
# commit, so a regression (an earlier stop) and an unrecorded advance
# both fail. When the set compiles, the frontier is ("done", None) and
# the set becomes an ARCH_ROOTS entry.
CORE_SET = [
    "kernel/platform/soc_i9/mmu_layout.tkb",
    "kernel/platform/soc_i9/timer.tkb",
    "kernel/mm/address_space.tkb",
    "kernel/kernel/process.tkb",
    "kernel/kernel/fd_table.tkb",
    "kernel/mm/process_image.tkb",
    "kernel/init/boot_prologue.tkb",
    "kernel/kernel/profile_session.tkb",
    "kernel/init/production_workload.tkb",
    # #1841 slice 14: defines user_range_leaf_table_span and
    # user_probe_root_write_byte, which address_space and process_image
    # call; it uncovers no further undefined name.
    "kernel/mm/user_memory.tkb",
    # #1841 slice 16 (maintainer decision D1 A): the arch operations over
    # kernel/mm types. No image links them yet; this is their only compile.
    "kernel/arch/riscv/mm/mmu_space.tkb",
    # #1841 slice 17: the line discipline. It uses terminal_state.tkb, which
    # names its TerminalIoAfter and terminal_io_edit without `use` (a `use`
    # back would be a cycle).
    "kernel/drivers/serial/terminal_io.tkb",
    # #1841 slice 20: calls mmu_process_stack_window_init once the memory
    # map is applied; it uncovers platform_memory_detect.
    "kernel/init/boot_memory.tkb",
    # #1841 slice 21: the platform half of the boot.
    "kernel/platform/soc_i9/memory.tkb",
    "kernel/platform/soc_i9/uart.tkb",
    "kernel/platform/soc_i9/world_stop.tkb",
    # #85: what interrupt_wait and interrupt_notify call on riscv32.
    "kernel/arch/riscv/kernel/event_wait.tkb",
    # #1841 slice 22: no block device yet, behind memory.tkb's interface.
    "kernel/platform/soc_i9/block_absent.tkb",
    # #1841 slice 24: the syscall layer, over riscv syscall_entry,
    # signal_frame and syscall_number, with the network and the fan absent.
    # It defines the four deliveries process.tkb calls and uncovers the
    # names below.
    "kernel/platform/soc_i9/net_absent.tkb",
    "kernel/platform/soc_i9/fan_absent.tkb",
    "kernel/kernel/syscall.tkb",
    # #1563 slice 34: execve's image from ext2.
    "kernel/init/exec.tkb",
    # #1841 slice 25: what user_entry.S and the generated entries call.
    "kernel/arch/riscv/kernel/user_entry.tkb",
]
CORE_FRONTIER = ("type-check", "Undefined function: "
                 "syscall_test_lifecycle_persistent_shell_clear")
# The functions the core set's type-check reports undefined (#1841 slice
# 7). The first diagnostic alone does not move when a slice defines a name
# reported later, so the whole set is pinned: a new name is a regression,
# and a name gone without its removal here is an unrecorded advance. A
# function whose body already failed may hide further names, so a slice
# can also add names it uncovers; it records them here.
# #1841 slice 24: the first group is what kernel/init/production.tkb and
# exec.tkb define; the second is the platform's shutdown and the hang report.
CORE_UNDEFINED = frozenset("""
kernel_ext2_reclaim_drained_note kernel_init_boot_fixture_poll
kernel_syscall_persistent_shell_active
kernel_syscall_persistent_shell_checkpoint_selected
kernel_syscall_private
syscall_test_lifecycle_extras_exec
syscall_test_lifecycle_listener_ready_label
syscall_test_lifecycle_persistent_shell_clear

platform_shutdown uart_irq_hang_active_cpu
""".split())
UNDEFINED_RE = re.compile(r"Undefined function: ([A-Za-z_][A-Za-z_0-9]*)")
# The core set's other diagnostics, (file, message) (#1841 slice 16). Until
# then only undefined functions and the first diagnostic were compared, so
# an ordinary type error in any core file passed. Shrink-only: a
# diagnostic that is neither here nor an undefined function is refused, and
# so is a row the compiler no longer reports. A file under ARCH_DIR may
# report nothing at all, not even an undefined function. Not seen: a second
# error with the same file and message as a row, an error the compiler does
# not reach in a function that has already failed, and whatever the phases
# after type-check would report.
CORE_DIAGNOSTICS = frozenset()
CORE_SUMMARY_RE = re.compile(
    r"^Error: \d+ function\(s\) failed to type-check \(listed above\)$")


def undefined_failures(out, pinned=None):
    pinned = CORE_UNDEFINED if pinned is None else pinned
    found = set(UNDEFINED_RE.findall(out))
    failures = []
    if found - pinned:
        failures.append("core set: newly undefined %s -- a regression, or "
                        "names a slice uncovered: record them in "
                        "CORE_UNDEFINED" % " ".join(sorted(found - pinned)))
    if pinned - found:
        failures.append("core set: %s now defined -- remove them from "
                        "CORE_UNDEFINED in this commit"
                        % " ".join(sorted(pinned - found)))
    return failures


def diagnostic_failures(out, pinned=None):
    pinned = CORE_DIAGNOSTICS if pinned is None else pinned
    failures = []
    found = set()
    for line in out.splitlines():
        if (not line.strip() or PHASE.match(line)
                or CORE_SUMMARY_RE.match(line)):
            continue
        match = DIAG.match(line)
        if match is None:
            failures.append("core set: unrecognized compiler output: " + line)
            continue
        key = match.groups()
        undefined = UNDEFINED_RE.fullmatch(key[1]) is not None
        if key[0].startswith(ARCH_DIR + "/"):
            failures.append("core set: a riscv arch file must report "
                            "nothing: " + line)
        elif not undefined:
            found.add(key)
            if key not in pinned:
                failures.append("core set: unexpected diagnostic: " + line)
    for path, message in sorted(pinned - found):
        failures.append("core set: %s no longer reports %r -- remove it from "
                        "CORE_DIAGNOSTICS in this commit" % (path, message))
    return failures


PHASES = ["parse", "type-check", "unused-check", "lower", "done"]


ARCH_FACTS = "_build/riscv32-arch-facts"

# What the control plants in a core file: a type error that is not an
# undefined name.
CORE_PLANT = ("\nfn core_check_planted() -> usize {\n    return true;\n}\n")
CORE_PLANT_FILES = ["kernel/arch/riscv/mm/mmu.tkb",
                    "kernel/mm/address_space.tkb"]


def core_failures(takibi, frontier=None, cwd=None):
    want_phase, want_text = frontier or CORE_FRONTIER
    proc, out = arch_compile(takibi, CORE_SET, cwd=cwd, extra=["--regions"])
    phase, why = compile_phase(out)
    if phase not in PHASES:
        return ["core set: no phase reported (%s)\n%s" % (why, out.strip())]
    if frontier is None:
        failures = undefined_failures(out) + diagnostic_failures(out)
        if failures:
            return failures
    first = next((l for l in out.splitlines()
                  if l.strip() and not l.startswith("takibi-phase")), "")
    if phase == want_phase and (want_text is None or want_text in first):
        return []
    if PHASES.index(phase) < PHASES.index(want_phase):
        return ["core set regressed: stops at phase %s, pinned %s (%s)\n%s"
                % (phase, want_phase, want_text, first)]
    return ["core set frontier moved to phase %s: %s -- record it in "
            "CORE_FRONTIER in this commit" % (phase, first)]


# GitHub issue #1601 (maintainer decision 2026-12-20): RV32 has no general
# 64-bit store. A two-word store can tear under the hi, lo, hi reader of
# D35-1, so no riscv arch file may define atomic_u64_store, and an RV32
# compile that reaches a caller fails there ("Undefined function"). Since
# #1841 slice 6b no kernel caller remains: a value stored outright is
# AtomicU64Cell (a sequence lock on RV32), so the core set no longer
# reports an undefined store caller and only the definition scan stays.
# The cell's compiler-checked writer capability is #1921.
NO_STORE_FN = "atomic_u64_store"
NO_STORE_RE = re.compile(r"\bfn\s+" + NO_STORE_FN + r"\b")


# GitHub issue #1933 (decision A2): the witness that a caller of the
# general store fails is a dedicated root, not the core set (which has no
# store caller left since #1841 moved stores to AtomicU64Cell). It must
# stop at type-check with exactly this diagnostic first.
NO_STORE_WITNESS = (
    'use "kernel/arch/@/kernel/atomic_u64.tkb";\n'
    "let mut no_store_witness_cell: AtomicU64;\n"
    "fn no_store_witness() {\n"
    "    atomic_u64_store(&no_store_witness_cell, 1);\n"
    "}\n")
NO_STORE_DIAGNOSTIC = "Undefined function: " + NO_STORE_FN


def no_store_witness_out(takibi, cwd=None):
    """Compile NO_STORE_WITNESS in cwd's tree; return (phase, first line)."""
    with tempfile.TemporaryDirectory(prefix="riscv32-nostore-root-") as tmp:
        src = os.path.join(tmp, "no_store_witness.tkb")
        with open(src, "w") as f:
            f.write(NO_STORE_WITNESS)
        _, out = arch_compile(takibi, [src], cwd=cwd)
    first = next((l for l in out.splitlines()
                  if l.strip() and not l.startswith("takibi-phase")), "")
    return compile_phase(out)[0], first, out


def no_store_failures(arch_dir=ARCH_DIR, core_out=None):
    bad = []
    for root, _, names in os.walk(arch_dir):
        for n in sorted(names):
            if not n.endswith(".tkb"):
                continue
            path = os.path.join(root, n)
            with open(path) as f:
                if NO_STORE_RE.search(f.read()):
                    bad.append("%s defines %s: RV32 has no general 64-bit "
                               "store (#1601; the checked store is #1921)"
                               % (path, NO_STORE_FN))
    if core_out is not None and NO_STORE_DIAGNOSTIC not in core_out:
        bad.append("the no-store witness root no longer fails with %r "
                   "first; if #1921 brought a checked store, update "
                   "no_store_failures" % NO_STORE_DIAGNOSTIC)
    return bad


ARCH_STUBS = {}  # none since #1841 slice 25
STUB_MARKER = "riscv stub:"
RISCV_RUNNERS = ["Makefile"]  # plus scripts/run_riscv32_*.py, found below


def arch_compile(takibi, roots, cwd=None, extra=(), facts=None):
    # GitHub issue #1860 stage 2: --facts writes useclosure.tsv for the
    # use-closure ratchet (scripts/use_closure_inventory_riscv32.tsv).
    if facts:
        extra = list(extra) + ["--facts", facts]
    proc = subprocess.run(
        [takibi] + roots + list(extra) + ["--target", TRIPLE, "--arch-dir", ARCH_DIR,
         # The image's ISA (rv32ima, as llvm-mc assembles ARCH_ASM): the
         # atomics need +a (#1601, atomic_u64.tkb).
         "--features", "+m,+a", "--internal-no-object", "--internal-report-phase",
         "--internal-allow-unused"],
        capture_output=True, text=True, cwd=cwd)
    return proc, proc.stdout + "\n" + proc.stderr


def stub_failures(arch_dir=ARCH_DIR, stubs=None, runners=None):
    """The `riscv stub:` markers must be exactly ARCH_STUBS, each naming its
    issue, and no runner may name a stub's file."""
    stubs = ARCH_STUBS if stubs is None else stubs
    if runners is None:
        runners = RISCV_RUNNERS + sorted(
            os.path.join("scripts", n) for n in os.listdir("scripts")
            if n.startswith("run_riscv32_") and n.endswith(".py"))
    failures = []
    found = {}
    for top, _, names in os.walk(arch_dir):
        for name in names:
            path = os.path.join(top, name)
            with open(path, errors="replace") as f:
                for line in f:
                    if STUB_MARKER in line:
                        found[path] = line.split(STUB_MARKER, 1)[1].split()[:1]
    for path in sorted(set(found) | set(stubs)):
        want = stubs.get(path)
        got = found.get(path)
        if want is None:
            failures.append("%s: unlisted '%s' marker" % (path, STUB_MARKER))
        elif got is None:
            failures.append("%s: listed stub has no '%s' marker" % (path, STUB_MARKER))
        elif got != [want]:
            failures.append("%s: stub marker names %s, want %s" % (path, got, want))
    for runner in runners:
        with open(runner, errors="replace") as f:
            text = f.read()
        for path in stubs:
            # A basename counts only on a riscv path: arm64 has files of
            # the same names (user_entry_extern.tkb, el1_resume_probe.tkb).
            base = re.escape(os.path.basename(path))
            if path in text or re.search(r"riscv[^\s]*/" + base, text) \
                    or re.search(r"(^|[\s\"'])" + base, text):
                failures.append("%s names stub file %s: a running lane may "
                                "not link a riscv stub" % (runner, path))
    return failures


def arch_tree_without(tmp, gone):
    """Symlink this checkout's tracked top level into tmp, except that the
    directories on the way to `gone` are real and `gone` is left out."""
    parts = gone.split("/")
    src_dir, dst_dir = ".", tmp
    for depth, name in enumerate(parts):
        for entry in os.listdir(src_dir):
            if entry == name or entry in ("_build", ".git"):
                continue
            os.symlink(os.path.abspath(os.path.join(src_dir, entry)),
                       os.path.join(dst_dir, entry))
        if depth == len(parts) - 1:
            break
        src_dir = os.path.join(src_dir, name)
        dst_dir = os.path.join(dst_dir, name)
        os.mkdir(dst_dir)


def arch_riscv(takibi):
    takibi = os.path.abspath(takibi)
    failures = []
    shutil.rmtree(ARCH_FACTS, ignore_errors=True)  # no stale root's table
    for index, (root, _) in enumerate(ARCH_ROOTS):
        proc, out = arch_compile(takibi, root, extra=arch_root_extra(root),
                                 facts=os.path.abspath(os.path.join(ARCH_FACTS, str(index))))
        phase, why = compile_phase(out)
        if proc.returncode != 0 or phase != "done":
            failures.append("%s: exit %d, phase %s\n%s" % (
                root, proc.returncode, phase or why, out.strip()))
    for src in ARCH_ASM:
        proc = subprocess.run(
            ["llvm-mc-20", "--triple=" + TRIPLE, "--mattr=+m,+a",
             "--filetype=obj", src, "-o", os.devnull],
            capture_output=True, text=True)
        if proc.returncode != 0:
            failures.append("%s: llvm-mc exit %d\n%s" % (
                src, proc.returncode, proc.stderr.strip()))
    failures += stub_failures()
    failures += core_failures(takibi)
    phase, first, _ = no_store_witness_out(takibi)
    failures += no_store_failures(
        core_out=first if phase == "type-check" else "")
    for line in failures:
        print("FAIL riscv32-arch-riscv: " + line, file=sys.stderr)
    if failures:
        return 1
    # Control: each root without the arch file its slice added.
    for root, gone in ARCH_ROOTS:
        with tempfile.TemporaryDirectory(prefix="riscv32-arch-") as tmp:
            arch_tree_without(tmp, gone)
            proc, out = arch_compile(takibi, root, cwd=tmp,
                                     extra=arch_root_extra(root))
            if (proc.returncode == 0 or gone not in out
                    or "exception" in out.lower()):
                print("FAIL riscv32-arch-riscv-control: %s without %s: "
                      "exit %d, want a diagnostic naming the file\n%s"
                      % (root, gone, proc.returncode, out.strip()),
                      file=sys.stderr)
                return 1
    with tempfile.TemporaryDirectory(prefix="riscv32-stub-") as tmp:
        planted = os.path.join(tmp, "x.S")
        with open(planted, "w") as f:
            f.write("/* riscv stub: #1 */\n")
        runner = os.path.join(tmp, "runner.py")
        with open(runner, "w") as f:
            f.write("ASM = 'x.S'\n")
        if (stub_failures(tmp, {}, []) == []
                or stub_failures(tmp, {planted: "#1"}, [runner]) == []
                or stub_failures(tmp, {planted: "#1"}, []) != []):
            print("FAIL riscv32-arch-riscv-control: an unlisted stub or a "
                  "runner naming a stub was not refused", file=sys.stderr)
            return 1
        # D2715: a runner naming another arch's file of the same name is
        # not a stub link; one naming the riscv path is.
        other_arch = os.path.join(tmp, "arm64.mk")
        with open(other_arch, "w") as f:
            f.write("SRCS += kernel/arch/arm64/kernel/x.S\n")
        riscv_path = os.path.join(tmp, "riscv.mk")
        with open(riscv_path, "w") as f:
            f.write("SRCS += kernel/arch/riscv/kernel/x.S\n")
        if (stub_failures(tmp, {planted: "#1"}, [other_arch]) != []
                or stub_failures(tmp, {planted: "#1"}, [riscv_path]) == []):
            print("FAIL riscv32-arch-riscv-control: a same-named file of "
                  "another arch was refused, or a riscv path was not",
                  file=sys.stderr)
            return 1
    # Control: a riscv arch file that defines the general store is refused.
    with tempfile.TemporaryDirectory(prefix="riscv32-nostore-") as tmp:
        with open(os.path.join(tmp, "atomic_u64.tkb"), "w") as f:
            f.write("fn atomic_u64_store(cell: &mut AtomicU64, v: u64) { }\n")
        if not no_store_failures(tmp) or no_store_failures(tmp + "/none"):
            print("FAIL riscv32-arch-riscv-control: a riscv %s definition "
                  "was accepted" % NO_STORE_FN, file=sys.stderr)
            return 1
        if not no_store_failures(tmp + "/none", core_out=""):
            print("FAIL riscv32-arch-riscv-control: a core set with no "
                  "undefined store caller was accepted", file=sys.stderr)
            return 1
    # Control (#1933): a riscv atomic_u64_store added back to
    # atomic_u64.tkb makes the witness root compile past it, and the
    # witness check refuses that.
    with tempfile.TemporaryDirectory(prefix="riscv32-nostore-tree-") as tmp:
        gone = os.path.join(ARCH_DIR, "kernel", "atomic_u64.tkb")
        arch_tree_without(tmp, gone)
        with open(gone) as f:
            text = f.read()
        with open(os.path.join(tmp, gone), "w") as f:
            f.write(text + "\nfn atomic_u64_store(cell: &mut AtomicU64, "
                    "v: u64) { }\n")
        phase, first, out = no_store_witness_out(takibi, cwd=tmp)
        if not no_store_failures(os.path.join(tmp, "none"),
                                 core_out=first if phase == "type-check"
                                 else ""):
            print("FAIL riscv32-arch-riscv-control: a riscv %s added back "
                  "was not caught by the witness root (phase %s: %s)"
                  % (NO_STORE_FN, phase, first), file=sys.stderr)
            return 1
    # Control (#1841 slice 7): the undefined-name ratchet refuses an added
    # name and a dropped one.
    sample = ("Undefined function: kernel_tick_count_of\n"
              "Undefined function: mmu_pte_update\n")
    if (undefined_failures(sample, frozenset(["kernel_tick_count_of",
                                               "mmu_pte_update"]))
            or not undefined_failures(sample,
                                      frozenset(["kernel_tick_count_of"]))
            or not undefined_failures(sample, frozenset([
                "kernel_tick_count_of", "mmu_pte_update", "mmu_init_root"]))):
        print("FAIL riscv32-arch-riscv-control: the core undefined-name "
              "ratchet accepted a wrong set", file=sys.stderr)
        return 1
    # Control (#1841 slice 16): an ordinary type error planted in a riscv
    # arch file or in a neutral core file is refused by its own line. Both
    # passed before CORE_DIAGNOSTICS.
    for planted in CORE_PLANT_FILES:
        with tempfile.TemporaryDirectory(prefix="riscv32-core-") as tmp:
            arch_tree_without(tmp, planted)
            with open(planted) as f:
                text = f.read()
            with open(os.path.join(tmp, planted), "w") as f:
                f.write(text + CORE_PLANT)
            found = core_failures(takibi, cwd=tmp)
        if len(found) != 1 or planted not in found[0] \
                or "cannot unify bool with usize" not in found[0]:
            print("FAIL riscv32-arch-riscv-control: a type error planted in "
                  "%s: want one failure naming it, got %s"
                  % (planted, found), file=sys.stderr)
            return 1
    # Control: the pinned rows alone pass; a new diagnostic, a gone row, an
    # undefined function in an arch file and an unparsed line do not.
    row = ("kernel/kernel/a.tkb", "Unbound variable: x")
    sample = 'File "%s", line 1, character 2: %s\n' % row
    arch_line = ('File "%s/mm/mmu.tkb", line 1, character 2: Undefined '
                 'function: f\n' % ARCH_DIR)
    if (diagnostic_failures(sample, {row})
            or not diagnostic_failures(sample, frozenset())
            or not diagnostic_failures("", {row})
            or not diagnostic_failures(sample + arch_line, {row})
            or not diagnostic_failures(sample + "Error: other\n", {row})):
        print("FAIL riscv32-arch-riscv-control: the core diagnostic list "
              "accepted a wrong set", file=sys.stderr)
        return 1
    # Control: a frontier pinned later than the real one is a regression,
    # and one pinned earlier is an unrecorded advance; both are refused.
    if CORE_FRONTIER[0] != "done":
        later = ("done", None)
        wrong_text = (CORE_FRONTIER[0], "no diagnostic says this")
        earlier = ("parse", None)
        if (not core_failures(takibi, later)
                or not core_failures(takibi, wrong_text)
                or (CORE_FRONTIER[0] != "parse"
                    and not core_failures(takibi, earlier))):
            print("FAIL riscv32-arch-riscv-control: a wrong core frontier "
                  "was accepted", file=sys.stderr)
            return 1
    report_pass("riscv32-arch-riscv",
                "%d root(s) compile with --arch-dir %s, %d .S "
                "assemble, %d listed stub(s) unlinked; without an arch file "
                "the compile reports it; the %d-file mm/process core stops "
                "where pinned (%s); no riscv %s defined"
                % (len(ARCH_ROOTS), ARCH_DIR, len(ARCH_ASM), len(ARCH_STUBS),
                   len(CORE_SET), CORE_FRONTIER[0], NO_STORE_FN),
                roots=len(ARCH_ROOTS))
    return 0


def phase_control(takibi):
    cases = CaseCount()
    with tempfile.TemporaryDirectory(prefix="riscv32-phase-") as tmp:
        src = os.path.join(tmp, "p.tkb")
        for want, text, extra in PHASE_PROGRAMS:
            with open(src, "w") as f:
                f.write(text)
            for flag in (["--internal-report-phase"], []):
                cases.note()
                proc = subprocess.run(
                    [takibi, src, "--internal-no-object"] + extra + flag,
                    capture_output=True, text=True)
                out = proc.stdout + "\n" + proc.stderr
                got = compile_phase(out)[0]
                expect = want if flag else None
                if got != expect or (want == "done") != (proc.returncode == 0):
                    print("FAIL riscv32-phase-control %s%s: phase %r exit %d"
                          "\n%s" % (want, "" if flag else " (no flag)", got,
                                     proc.returncode, out), file=sys.stderr)
                    return 1
    report_pass("riscv32-phase-control",
                "parse, type-check and unused-check failures and a clean "
                "compile each report their phase, and only under "
                "--internal-report-phase", cases=cases.ran)
    return 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "--controls":
        return controls()
    if len(argv) == 3 and argv[1] == "phase-control":
        return phase_control(argv[2])
    if len(argv) == 3 and argv[1] == "arch-riscv":
        return arch_riscv(argv[2])
    if len(argv) == 3 and argv[1] == "standalone":
        return standalone(argv[2])
    if len(argv) == 3 and argv[1] == "ptr32-obligations-control":
        return ptr32_obligations_control(argv[2])
    if len(argv) >= 6 and argv[1] == "ptr32-obligations" and argv[4] == "--":
        return ptr32_obligations(argv[2], argv[3], argv[5:])
    if (len(argv) >= 8 and argv[1] == "ptr32-obligations"
            and argv[4] == "--known" and argv[6] == "--"):
        return ptr32_obligations(argv[2], argv[3], argv[7:], argv[5])
    if len(argv) >= 5 and argv[1] == "kernel-ptr32" and argv[3] == "--":
        return kernel_ptr32(argv[2], argv[4:])
    if (len(argv) >= 9 and argv[1] == "kernel-ptr32" and argv[3] == "--shared"
            and argv[5] == "--embed-placeholder" and argv[7] == "--"):
        return kernel_ptr32(argv[2], argv[8:], argv[4], argv[6])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
