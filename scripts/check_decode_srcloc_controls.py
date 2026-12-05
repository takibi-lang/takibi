#!/usr/bin/env python3
"""Controls for scripts/decode_srcloc.py (GitHub issue #1024).

A SrcLoc is file index << 20 | line; user_payload's fail_if prints it as
"srcloc=0x%08x". The decoder must split it at bit 20, name the file from the
table, say so when the index is not in it, and find every srcloc= in a
capture and nothing else.
"""

from contextlib import redirect_stdout
from io import StringIO
import os
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import decode_srcloc as d  # noqa: E402
from pass_line import report_pass  # noqa: E402

TABLE = {0: "kernel/arch/arm64/kernel/user_payload.tkb", 1: "lib/other.tkb"}

VALUES = [
    ("file 0", 0x0000005F, "kernel/arch/arm64/kernel/user_payload.tkb:95"),
    ("file 1, the largest line", 0x001FFFFF, "lib/other.tkb:1048575"),
    ("an index the table lacks", 0x00300001,
     "<file index 3 not in the table>:1"),
]

LOGS = [
    ("the fail_halt_at shape",
     ["boot", "userspace syscall fixture: failed srcloc=0x00100007", "exit"],
     ["srcloc: 0x00100007 = lib/other.tkb:7"]),
    ("a clean capture", ["userspace syscall fixture: ok"], []),
    # GitHub issue #1412: a probe names its own object's table.
    ("a tagged probe line",
     ["nested: FAIL refused exec result srcloc[probe]=0x00100003"],
     ["srcloc[probe]: 0x00100003 = probe.tkb:3"]),
    ("a tag with no table is skipped",
     ["termios: FAIL srcloc[absent]=0x00000001"], []),
]

PROBE = {0: "el0_fail.tkb", 1: "probe.tkb"}


def ordinary_lane_failure_order():
    root = Path(__file__).resolve().parents[1]
    runner = (root / "scripts/run_kernel_qemutest.sh").read_text()
    ordered = (
        '--log "$UART_LOG" --first-user-payload-failure',
        'host-side network peer reported failure',
        'scripts/kernel_init_failure.py',
        'scripts/validate_kernel_dmesg_timestamps.py',
    )
    offsets = [runner.index(part) for part in ordered]
    if offsets != sorted(offsets):
        return "ordinary QEMU reports a downstream failure before the EL0 assertion"
    historical = (
        "userspace syscall fixture: failed srcloc=0x003000ff\n"
        "userspace syscall fixture: failed srcloc=0x00300100\n"
        "peer-mutate: /mutable.txt was not a small file\n"
        "peer-mutate failed\n"
        'exit: init child pid=2 image="/bin/sh" code=1 withheld=0\n'
    )
    with TemporaryDirectory() as temp:
        base = Path(temp)
        facts = base / "user_payload_tkb.o.facts"
        facts.mkdir()
        table = facts / "srcloc.tsv"
        table.write_text("3\tkernel/arch/arm64/kernel/user_payload.tkb\n")
        uart = base / "uart.log"
        def run(capture, facts_dir):
            uart.write_text(capture)
            out = StringIO()
            with redirect_stdout(out):
                status = d.main(["decode_srcloc.py", "--facts-dir", str(facts_dir),
                                 "--default", "user_payload_tkb", "--log", str(uart),
                                 "--first-user-payload-failure"])
            if status != 0:
                raise AssertionError(f"report-only decoder exited {status}")
            return out.getvalue()

        output = run(historical, base)
        expected = (
            "FAIL kernel/user_payload: first syscall fixture assertion at "
            "kernel/arch/arm64/kernel/user_payload.tkb:255"
        )
        if not output.startswith(expected + "\n"):
            return f"historical capture did not lead with the EL0 assertion: {output!r}"
        if output.count("first syscall fixture assertion") != 1 or "srcloc: 0x00300100" not in output:
            return f"historical capture lost subsequent source locations: {output!r}"
        output = run(historical, base / "absent")
        if not output.startswith(
                "FAIL kernel/user_payload: first syscall fixture assertion at 0x003000ff\n"):
            return f"missing table lost raw first failure: {output!r}"
        output = run("userspace syscall fixture: ok\n", base)
        if output:
            return f"green reporting block added output: {output!r}"
        output = run('exit: init child pid=2 image="/bin/sh" code=1\n', base)
        if output:
            return f"unrelated init failure changed classification: {output!r}"
    return None


def main():
    failures = []
    ran = 0
    for label, value, expected in VALUES:
        ran += 1
        got = d.decode(TABLE, value)
        if got != expected:
            failures.append(f"{label}: got {got!r}, expected {expected!r}")
    for label, lines, expected in LOGS:
        ran += 1
        got = d.decode_log({None: TABLE, "probe": PROBE}, lines)
        if got != expected:
            failures.append(f"{label}: got {got!r}, expected {expected!r}")
    result = ordinary_lane_failure_order()
    if result is not None:
        failures.append(result)
    ran += 4
    if failures:
        for failure in failures:
            print(f"FAIL decode-srcloc controls: {failure}")
        return 1
    report_pass("decode-srcloc controls",
                f"{ran} cases: a SrcLoc splits at bit 20 into a named file and "
                "a line, an unknown index says so, and a capture yields each "
                "srcloc= (a tagged one against its object's table) and "
                "nothing else; ordinary QEMU names the first syscall fixture failure before downstream verdicts",
                cases=ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
