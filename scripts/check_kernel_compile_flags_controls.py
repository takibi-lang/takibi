#!/usr/bin/env python3
"""Controls for check_kernel_compile_flags.py (GitHub issue #781): a kernel
compile that bypasses KERNEL_COMPILE_FLAGS, one that respells a shared flag
beside it, a flags variable that respells one, and a kernel-compiling script
that spells its own flags, and an opt-out of a strict default (#1027) in
a kernel recipe, flags variable or unlisted script are each refused; an
x86_64 kernel compile without confinement, without the execution model
(#2671) or without the allowed callers (#2673) is refused, also through a
flags variable; the EL0 define and a
prerequisite line are not invocations; each raw-dereference ratchet line of
the real Makefile removed, made harmless or pointed at another object, and
each of its prerequisites removed, is refused (#2784); a check run on an
arm64 kernel's output that the AMD64 section of docs/BUILD_CHECKS.md does not
name is refused (#2778); the real Makefile and scripts are accepted."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import check_kernel_compile_flags as check  # noqa: E402
from pass_line import report_pass  # noqa: E402

BYPASS = ("\nplanted.o: kernel/kernel/main.tkb\n"
          "\t$(TAKIBI) $(KERNEL_QEMU_MAIN_TKB) --target $(QEMU_TARGET) "
          "--cpu $(QEMU_CPU) -o $@\n")
RESPELL = ("\nplanted.o: kernel/kernel/main.tkb\n"
           "\t$(TAKIBI) $(KERNEL_QEMU_MAIN_TKB) $(KERNEL_QEMU_COMPILE_FLAGS) "
           "--device-semantics-file kernel/x.tkb -o $@\n")
PATH_BYPASS = ("\nplanted.o:\n\tcd _build/x && $(abspath $(TAKIBI)) "
               "kernel/platform/qemu/init.tkb -o $(abspath $@)\n")
FLAGS_VAR = "\nKERNEL_PLANTED_FLAGS := $(KERNEL_QEMU_COMPILE_FLAGS) --regions\n"
EL0 = ("\ndefine KERNEL_PLANTED_EL0\n\t$(TAKIBI) $< --target $(RPI5_TARGET) -o $@\nendef\n")
PREREQ = "\nplanted.o: $(KERNEL_QEMU_MAIN_TKB) $(TAKIBI)\n"
OPT_OUT = ("\nplanted.o: kernel/kernel/main.tkb\n"
           "\t$(TAKIBI) $(KERNEL_QEMU_MAIN_TKB) $(KERNEL_QEMU_COMPILE_FLAGS) "
           "--allow-trap -o $@\n")
OPT_OUT_VAR = "\nKERNEL_PLANTED_FLAGS := $(KERNEL_QEMU_COMPILE_FLAGS) --no-frame-pointers\n"
AMD64 = ("\nplanted.o: kernel/arch/amd64/boot/main.tkb\n"
         "\t$(TAKIBI) $< $(KERNEL_AMD64_COMPILE_FLAGS) {} -o $@\n")
CALLERS = "--kernel-allowed-callers scripts/allowed_callers.tsv"
AMD64_VAR = ("\nKERNEL_PLANTED_FLAGS := $(KERNEL_AMD64_COMPILE_FLAGS) $(KERNEL_RAW_CONFINE)\n"
             "planted.o: kernel/arch/amd64/boot/main.tkb\n"
             "\t$(TAKIBI) $< $(KERNEL_PLANTED_FLAGS) -o $@\n")


def ratchet_cases(makefile, scripts):
    """One planted fault per real ratchet line or prerequisite, each of which
    must be refused; returns (failures, number of cases). The faults are made
    in the logical lines, parsed once: a whole check per fault would read the
    Makefile some sixty times."""
    lines = check.logical_lines(makefile)
    shared = set(check.PLATFORM_VARS) | check.flag_vars(lines)
    ratchets = [i for i, (_, line) in enumerate(lines)
                if check.RATCHET_RE.match(line) and " el0 " not in line]
    failures, planted = [], 0

    def refused(i, changed):
        return check.ratchet_problems(lines[:i] + changed + lines[i + 1:], shared)[0]

    for i in ratchets:
        number, line = lines[i]
        for label, changed in (
                ("removed", []),
                ("followed by || true", [(number, line + " || true")]),
                ("on other facts", [(number, line.replace("$@.facts", "$<.facts"))]),
                ("commented out", [(number, "\t# " + line.lstrip("\t"))])):
            planted += 1
            if not refused(i, changed):
                failures.append(f"Makefile:{number}: the ratchet line {label} passed")
    dropped = 0
    for i, (number, line) in enumerate(lines):
        if not line.startswith("\t") and f" {check.RATCHET_DEPS}" in line:
            without = [(number, line.replace(f" {check.RATCHET_DEPS}", ""))]
            dropped += bool(refused(i, without))
    if len(ratchets) < 8:
        failures.append(f"only {len(ratchets)} ratchet lines in the Makefile")
    if dropped < len(ratchets):
        failures.append(f"only {dropped} of {len(ratchets)} rules refused without "
                        "their budget prerequisite")
    # And once through the whole check, so that it stays wired in.
    physical = makefile.split("\n")
    at = next((i for i, line in enumerate(physical)
               if check.RATCHET_RE.match(line) and " el0 " not in line), None)
    if at is None or not check.problems_in(
            "\n".join(physical[:at] + physical[at + 1:]), scripts)[0]:
        failures.append("the check passed without one ratchet line")
    return failures, planted + dropped + 1


def record_cases(makefile):
    """A check of an arm64 kernel's output without its AMD64 record (#2778);
    returns (failures, number of cases)."""
    doc = (check.ROOT / "docs" / "BUILD_CHECKS.md").read_text(encoding="ascii")
    command = "\tpython3 scripts/buildcheck_planted.py {}\n"
    rule = "\nplanted.ok: planted.tkb\n" + command
    variable = "\nPLANTED_FACTS = $(KERNEL_RPI5_MAIN_O).facts/x.tsv\n"
    built = "\n$(KERNEL_QEMU_ELF): planted.ld\n" + command.format("$@")
    named = doc.replace(check.AMD64_SECTION,
                        check.AMD64_SECTION + "\n\n`buildcheck_planted.py`")
    cases = {
        "a check on the facts is refused": (True, makefile + rule.format(
            "$(KERNEL_QEMU_MAIN_O).facts/x.tsv"), doc),
        "the same through a variable is refused": (True, makefile + variable
            + rule.format("$(PLANTED_FACTS)"), doc),
        "a check in the rule of a kernel is refused": (True, makefile + built, doc),
        "a name in the section is accepted": (False, makefile + built, named),
        "a name outside the section does not count": (True, makefile + built,
            "`buildcheck_planted.py`\n" + doc),
        "a check of another object is accepted": (False, makefile + rule.format(
            "$(KERNEL_AMD64_BOOT_O)"), doc),
        "a document without the section is refused": (True, makefile,
            doc.replace(check.AMD64_SECTION, "## Elsewhere")),
        "the real Makefile and document are accepted": (False, makefile, doc),
    }
    failures = []
    for label, (refuse, mk, text) in cases.items():
        problems, _ = check.amd64_record_problems(mk, text)
        if bool(problems) != refuse:
            failures.append(f"{label}: got {problems}")
    return failures, len(cases)


def main():
    makefile = (check.ROOT / "Makefile").read_text(encoding="ascii")
    names = check.kernel_scripts(makefile)
    scripts = {n: (check.ROOT / n).read_text(encoding="ascii") for n in names}
    one = names[0] if names else None
    spelled = {**scripts, one: scripts[one].replace(
        "*kernel_compile_flags(),", '"--regions",')} if one else scripts
    unlisted = {**scripts, "scripts/planted_kernel_check.py":
                "kernel_compile_flags(); ['--internal-allow-unused']"}
    exempt_el0 = makefile + EL0.replace("KERNEL_PLANTED_EL0", "KERNEL_EL0_COMPILE")
    cases = {
        "a kernel compile without the shared flags is refused": (True, makefile + BYPASS, scripts),
        "a respelled shared flag beside them is refused": (True, makefile + RESPELL, scripts),
        "a kernel/*.tkb path compile without them is refused": (True, makefile + PATH_BYPASS, scripts),
        "a flags variable respelling a shared flag is refused": (True, makefile + FLAGS_VAR, scripts),
        "an unlisted define compiling for a kernel target is refused": (True, makefile + EL0, scripts),
        "a script spelling its own flags is refused": (True, makefile, spelled),
        "an opt-out in a kernel compile is refused": (True, makefile + OPT_OUT, scripts),
        "an opt-out in a kernel flags variable is refused": (True, makefile + OPT_OUT_VAR, scripts),
        "an opt-out in an unlisted kernel script is refused": (True, makefile, unlisted),
        "an x86_64 kernel compile without confinement is refused":
            (True, makefile + AMD64.format(
                "$(KERNEL_EXECUTION_MODEL) " + CALLERS), scripts),
        "an x86_64 kernel compile without the execution model is refused":
            (True, makefile + AMD64.format(
                "$(KERNEL_RAW_CONFINE) " + CALLERS), scripts),
        "an x86_64 kernel compile without the allowed callers is refused":
            (True, makefile + AMD64.format(
                "$(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL)"), scripts),
        "the same through a flags variable is refused": (True, makefile + AMD64_VAR, scripts),
        "an x86_64 kernel compile with all three is accepted":
            (False, makefile + AMD64.format(
                "$(KERNEL_RAW_CONFINE) $(KERNEL_EXECUTION_MODEL) " + CALLERS),
             scripts),
        "the EL0 define is exempt": (False, exempt_el0, scripts),
        "a prerequisite line is not an invocation": (False, makefile + PREREQ, scripts),
        "the real Makefile and scripts are accepted": (False, makefile, scripts),
    }
    failures = []
    for label, (refuse, mk, sc) in cases.items():
        problems, _ = check.problems_in(mk, sc)
        if bool(problems) != refuse:
            failures.append(f"{label}: got {problems}")
    ratchet_failures, ratchet_count = ratchet_cases(makefile, scripts)
    failures += ratchet_failures
    record_failures, record_count = record_cases(makefile)
    failures += record_failures
    if len(names) < 3:
        failures.append(f"only {len(names)} kernel-compiling scripts found; "
                        "the script controls examined too little")
    for failure in failures:
        print(f"ERROR\tkernel-compile-flags-controls: {failure}")
    if failures:
        print("FAIL kernel-compile-flags-controls")
        return 1
    report_pass("kernel-compile-flags-controls",
                "bypass, respelling, flags-variable, unlisted define, "
                "script, opt-out and x86_64 cases refused; "
                f"{ratchet_count} planted ratchet faults refused; {record_count} AMD64 "
                "record cases judged; EL0 define, prerequisites "
                "and the real tree accepted",
                cases=len(cases) + ratchet_count + record_count)
    return 0


if __name__ == "__main__":
    sys.exit(main())
