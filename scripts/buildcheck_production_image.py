#!/usr/bin/env python3
"""A production image links no kernel-test file.

GitHub issue #1630 (maintainer decision D43 (C)): each platform has a
production root, kernel/platform/<platform>/production.tkb, which boots
without the self-test driver, the boot probes and the ext2 fixture. Every
land builds it, and this check reads the depfile the build just wrote: the
compiled `use` closure, which is every file the program's names can resolve
to. A file that scripts/trust_class.tsv classes as test (kernel-test,
#1621), or one under kernel/tests/, is refused there. GitHub issue #1629
inverted the last production paths that called kernel-test files directly
(the counter hooks): a production file reaches a test fixture only through a
root-supplied hook, which the production root defines itself.

The check is the depfile's, not a boot: no lane runs a production image on
every land (D43). It does not decide that the image works, only that the
test machinery left it.

GitHub issues #1743 and #1769: with --elf, the linked image is read too.
The workload-progress syscall's hooks are root-supplied, and a production
root refuses every tag, so after --gc-sections the kernel functions only
those hooks reach are absent. TEST_CONTROL_ONLY lists them; finding one in
the image means a production path reaches it again (the hang-core spin and
the real EL1 preemption window were open to every process before).

Usage: buildcheck_production_image.py DEPFILE [--elf ELF]
"""

import subprocess

import sys
from pathlib import Path

import trust_class
from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent

def compiled(depfile: Path) -> set[str]:
    """The `.tkb` sources on the depfile's first rule line, repo-relative."""
    first = depfile.read_text().replace("\\\n", " ").split("\n", 1)[0]
    _, _, prerequisites = first.partition(":")
    result = set()
    for word in prerequisites.split():
        path = Path(word)
        if path.is_absolute():
            try:
                path = path.relative_to(ROOT)
            except ValueError:
                continue
        text = path.as_posix()
        if text.startswith("kernel/") and text.endswith(".tkb"):
            result.add(text)
    return result


# Kernel functions reached only from the test root's workload-progress
# hooks (kernel/kernel/test_control_evidence.tkb).
TEST_CONTROL_ONLY = (
    "uart_irq_hang_arm",
    "kernel_process_el1_preempt_scenario",
    "kernel_process_el1_preempt_real_open",
    "kernel_process_el1_preempt_real_close",
    "kernel_process_el1_preempt_real_close_cross",
    "kernel_process_protocol_trace_open",
    "kernel_process_protocol_trace_close",
    "kernel_process_spread_timer_progress",
    "kernel_process_stack_owner_probe",
    "syscall_probe_ext2_position_holder",
    "kernel_process_uart_record_parent_progress",
    # GitHub issue #1802: the reverted-control selector word and its readers.
    "test_reverted_control",
    "nic_irq_evidence_core",
    "kernel_process_probe_tick_state",
)


def linked_symbols(elf: Path) -> set[str]:
    out = subprocess.run(["llvm-nm-20", "--defined-only", str(elf)],
                         check=True, capture_output=True, text=True).stdout
    return {line.split()[-1] for line in out.splitlines() if line.split()}


def image_problems(symbols: set[str]) -> list[str]:
    return [f"{name}: a test-control hook's callee is linked into a production "
            "image; reach it only from kernel/kernel/test_control_evidence.tkb"
            for name in TEST_CONTROL_ONLY if name in symbols]


def problems(sources: set[str], table: trust_class.Table) -> list[str]:
    found = []
    for name in sorted(sources):
        if name.startswith(trust_class.TEST_TREE):
            found.append(f"{name}: a kernel/tests file in a production image")
        elif name in table.test:
            found.append(f"{name}: a kernel-test file (scripts/trust_class.tsv) "
                         "in a production image; reach it from a test root only")
    return found


def main(argv: list[str]) -> int:
    if len(argv) not in (2, 4) or (len(argv) == 4 and argv[2] != "--elf"):
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    depfile = Path(argv[1])
    elf = Path(argv[3]) if len(argv) == 4 else None
    if not depfile.exists():
        print(f"FAIL production-image: {depfile} does not exist", file=sys.stderr)
        return 1
    table, table_errors = trust_class.read_table()
    sources = compiled(depfile)
    errors = table_errors + problems(sources, table)
    if elf is not None:
        if not elf.exists():
            errors.append(f"{elf} does not exist")
        else:
            errors += image_problems(linked_symbols(elf))
    if not sources:
        errors.append(f"{depfile}: names no kernel source")
    for error in errors:
        print(f"ERROR production-image: {error}")
    if errors:
        print(f"FAIL production-image: {len(errors)} problem(s)")
        return 1
    report_pass("production-image",
                "the production image links no kernel-test file"
                + (" and no test-control callee" if elf is not None else ""),
                sources=len(sources))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
