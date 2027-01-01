#!/usr/bin/env python3
"""GitHub issue #2134: the linux_user programs in the reference interpreter.

Runs each program that `make linuxbuild` built twice, natively and in the
interpreter of the common IR (docs/IR_INTERPRETER.md), and compares output and
exit status. The interpreter must run a program to the same end, or refuse it
for the reason that REFUSED names. A program that is refused without being
listed, or that is listed and runs, is an error: nothing is skipped silently.
The same holds for VIOLATIONS, the programs that break a rule.

`make linuxcheck` runs it with --quick: without the programs in EXPENSIVE, and
with a lower limit of instructions for the others. A new program is therefore
compared at every land, and fails there if it is too long. The limit counts
instructions, not seconds, so a busy host does not change the result.
"""
import argparse
import concurrent.futures
import re
import subprocess
import sys

# What the interpreter cannot run, and the text of its refusal.
REFUSED = {
    "amd64_exception_frame": "external function 'harness_install'",
    "amd64_signal_frame": "external function 'h_capture'",
    "byte_slice": "limit of instructions",  # about 4,000,000,000 of them
    "fdt": "limit of instructions",         # runs with --long
    "generic_variant": "a published record",
    "io_span": "external function 'linux_syscall'",
    "protocol_live": "device memory",
    "protocol_snapshot": "device memory",
    "protocol_tx": "device memory",
    "protocol_txrx": "device memory",
    "publish": "a published record",
    "range_words": "external function 'linux_alignment_check'",
    "virtio_net_reply": "device memory",
    "virtio_net_tx": "device memory",
    "virtio_pci": "device memory",  # the block driver's rings
    "wait_status": "external function 'linux_syscall'",
    "xhci_regs": "device memory",  # its last two lines; the ones before are compared
}
# Programs that break a borrow rule nothing enforces yet (#2135), and the text
# of the report. One that no longer does must leave this list.
VIOLATIONS = {
    "elf64_validate": "exclusive borrow of 'image_backing'",
    "index_base_order": "exclusive borrow of 'backing'",
}
# Its compile has a rule of its own, and every run needs linux_syscall.
NOT_RUN = {"ext2_host"}
LONG = {"fdt": 10_000_000_000}
LIMIT = 200_000_000
SHORT = 1_000_000  # for a program listed above as too long
# Left out of --quick.
EXPENSIVE = {"acpi", "amd64_tables", "block_cache", "intrusive_pool", "lz4", "pci",
             "pool_container", "pool_space_replay", "riscv_fdt", "tcp_pool_shape", "u64_div",
             "uart_rx_ring"}
QUICK_LIMIT = 1_000_000  # below half a second of CPU time
TOO_LONG = """{name} runs more than {limit} instructions in the interpreter, the limit
  of `make linuxcheck` for one program. Make its loops shorter if that tests as
  much. If not, add it to EXPENSIVE in scripts/ir_interp_check.py: `make
  fullcheck` still compares it."""


def compiles(objects):
    """The compile command of each program, as make would run it."""
    text = subprocess.run(["make", "-nB", "--no-print-directory", *objects],
                          capture_output=True, text=True, check=True).stdout
    found = {}
    for line in text.replace("\\\n", " ").splitlines():
        match = re.search(r" -o linux_user/(\w+)/\1_exe\.o ", line)
        if match and "--external-entry main" in line:
            line = re.sub(r" --facts \S+| --require-ir", "", line)
            found[match.group(1)] = line.split()
    return found


def run(name, command, long, quick_limit=None):
    refusal = None if long and name in LONG else REFUSED.get(name)
    limit = SHORT if refusal and refusal.startswith("limit") else LONG.get(name, LIMIT)
    limit = quick_limit or limit
    native = subprocess.run([f"linux_user/{name}/{name}.exe"], capture_output=True)
    ours = subprocess.run([*command, "--internal-ir-run", "main",
                           "--internal-ir-run-limit", str(limit)], capture_output=True)
    message = ours.stderr.decode(errors="replace")
    if quick_limit and ours.returncode == 126 and "limit of instructions" in message:
        return name, "FAIL", TOO_LONG.format(name=name, limit=quick_limit)
    for status, verdict, reason in ((126, "refused", refusal),
                                    (124, "violates", VIOLATIONS.get(name))):
        if reason:
            if ours.returncode != status or reason not in message:
                return name, "FAIL", (f"expected '{reason}', got status "
                                      f"{ours.returncode}\n{message}")
            # What it printed before that must agree too.
            if native.stdout.startswith(ours.stdout):
                return name, verdict, reason
    if (ours.returncode, ours.stdout) == (native.returncode, native.stdout):
        return name, "same", ""
    return name, "FAIL", (f"status {ours.returncode}, natively {native.returncode}\n"
                          f"{message}  output   {ours.stdout[-200:]!r}\n"
                          f"  natively {native.stdout[-200:]!r}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--long", action="store_true",
                        help="also run the program that needs minutes")
    parser.add_argument("--quick", action="store_true",
                        help="leave out the expensive programs and limit the others")
    parser.add_argument("--quick-limit", type=int, default=QUICK_LIMIT,
                        help="instructions for one program with --quick")
    parser.add_argument("objects", nargs="+", help="linux_user/X/X_exe.o")
    args = parser.parse_args()
    too_long = {name for name, why in REFUSED.items() if why.startswith("limit")}
    left_out = NOT_RUN | (EXPENSIVE | too_long if args.quick else set())
    objects = [o for o in args.objects if o.split("/")[1] not in left_out]
    commands = compiles(objects)
    missing = [o for o in objects if o.split("/")[1] not in commands]
    if missing or not commands:
        sys.exit(f"ir_interp_check: no compile command found for {missing}")
    # A partial run, by hand or in a test, does not judge the lists.
    listed = set(REFUSED) | set(VIOLATIONS) | EXPENSIVE | NOT_RUN
    given = {o.split("/")[1] for o in args.objects}
    unknown = sorted(listed - given) if len(given) > len(listed) else []
    if unknown:
        sys.exit(f"ir_interp_check: a listed program does not exist: {unknown}")
    counts = {"same": 0, "refused": 0, "violates": 0, "FAIL": 0}
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for name, verdict, detail in pool.map(
                lambda item: run(*item, args.long,
                                 args.quick_limit if args.quick else None), sorted(commands.items())):
            counts[verdict] += 1
            if verdict != "same":
                print(f"{verdict:8} {name}: {detail}")
    print(f"ir_interp_check: {counts['same']} programs end as the compiled ones do, "
          f"{counts['refused']} refused and "
          f"{counts['violates']} breaking a borrow rule as listed, {counts['FAIL']} failed, "
          f"{len(args.objects) - len(objects)} not run ({', '.join(sorted(given & left_out))})")
    sys.exit(1 if counts["FAIL"] else 0)


if __name__ == "__main__":
    main()
