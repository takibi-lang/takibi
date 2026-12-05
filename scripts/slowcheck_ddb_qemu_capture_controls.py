#!/usr/bin/env python3
"""Deterministic controls for QEMU DDB and mmap rollback capture predicates.

Reduced real captures keep the two BREAK sources' evidence independent of
what the validator happens to ask. No QEMU, port, board or lease is opened.
"""

import contextlib
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import ddb_qemu_checks as checks
import validate_kernel_ddb_qemu as validator
from pass_line import CaseCount, report_pass

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "scripts/fixtures"
CASES = CaseCount()


def run(text, metadata, hold, expected=None, *, external=False, absent=None):
    CASES.note()
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        (root / "uart.txt").write_text(text, encoding="ascii")
        (root / "metadata.json").write_text(json.dumps(metadata), encoding="ascii")
        (root / "hold.txt").write_text(hold, encoding="ascii")
        output = io.StringIO()
        arguments = ["--log", str(root / "uart.txt"),
                     "--metadata", str(root / "metadata.json"),
                     "--hold-log", str(root / "hold.txt")]
        if external:
            result = subprocess.run(
                [sys.executable, str(ROOT / "scripts/validate_kernel_ddb_qemu.py"), *arguments],
                capture_output=True, text=True, timeout=5)
            status = result.returncode
            output.write(result.stdout + result.stderr)
        else:
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                status = validator.main(arguments)
    if absent is not None and absent in output.getvalue():
        raise SystemExit(f"FAIL ddb-qemu capture unexpected {absent}: {output.getvalue()}")
    if expected is None:
        if status != 0 or "capture predicates satisfied" not in output.getvalue():
            raise SystemExit("FAIL ddb-qemu capture positive: " + output.getvalue())
    elif status == 0 or any(part not in output.getvalue() for part in
                            ([expected] if isinstance(expected, str) else expected)):
        raise SystemExit(f"FAIL ddb-qemu capture negative {expected}: status={status}, {output.getvalue()}")


def mmap_rollback_uart():
    runner = ROOT / "scripts/run_kernel_alloc_rollback_qemutest.sh"
    marker = b"mmap-noslot-retry-ok"
    prefix = b"boot done\n"
    failure = b"mmap refusal and same-address retry not observed"
    with tempfile.TemporaryDirectory() as temporary:
        log = Path(temporary) / "uart.txt"
        for name, line, accepted in (
                ("LF", marker + b"\n", True),
                ("CRLF", marker + b"\r\n", True),
                ("ash echo", b" # echo " + marker + b"\r\n", False),
                ("missing", b" # unrelated shell output\n", False),
                ("suffix", marker + b"-extra\r\n", False)):
            CASES.note()
            log.write_bytes(prefix + line)
            result = subprocess.run(["bash", str(runner), "--check-mmap-verdict", str(log)],
                                    capture_output=True, timeout=5)
            if accepted:
                if result.returncode != 0:
                    raise SystemExit(f"FAIL mmap rollback UART {name}: {result}")
            elif result.returncode != 1 or failure not in result.stderr:
                raise SystemExit(f"FAIL mmap rollback UART {name}: {result}")


def main():
    mmap_rollback_uart()
    for source in ("uart", "software"):
        text = (FIXTURES / f"ddb_qemu_{source}.txt").read_text(encoding="ascii")
        metadata = json.loads((FIXTURES / f"ddb_qemu_{source}.json").read_text(encoding="ascii"))
        hold = (FIXTURES / "ddb_qemu_uart_hold.txt").read_text(encoding="ascii") if source == "uart" else ""
        run(text, metadata, hold, external=True)
        run(text.replace("\n", "\r\n"), metadata, hold.replace("\n", "\r\n"))
        replacements = checks.replacements(metadata, checks.entry_cpu(text))
        for name, expression, minimum, maximum, applies in checks.REQUIREMENTS:
            if applies not in (source, "both"):
                continue
            for key, value in replacements.items():
                expression = expression.replace("{" + key + "}", value)
            missing = re.sub(expression, "", text, flags=re.MULTILINE)
            if missing == text:
                raise SystemExit("FAIL ddb-qemu capture fixture does not exercise " + name)
            run(missing, metadata, hold, name)
            if maximum is not None:
                extra = re.search(expression, text, re.MULTILINE).group(0)
                run(text + extra + "\n", metadata, hold, name)
        for wrong, diagnosis in (({**metadata, "kernel_address": metadata["kernel_address"] + 1}, "kernel read address"),
                                 ({**metadata, "break_source": "invalid"}, "validation inputs"),
                                 ({**metadata, "kernel_address": -1}, "validation inputs"),
                                 ([], "validation inputs")):
            run(text, wrong, hold, diagnosis)
        if source == "uart":
            missing_sgi = text.replace("ddb: intr count cpu=1 intid=2 count=8\n", "")
            failed_boot = "smp bringup: core1 failed\n"
            started = "smp bringup: core1 psci+el1+takibi+own-timer ok\n"
            predicates = ("fixture SGI counted on CPU 1: expected 1 matching line(s), found 0",
                          "BREAK inspection did not resume boot (individual capture predicates above)")
            note = "NOTE kernel/qemu ddb:"
            run(failed_boot + missing_sgi, metadata, hold,
                (*predicates, f"{note} CPU 1 startup was not confirmed"))
            for report in (started, "smp bringup: core1 idle but no ticks\n"):
                run(report + missing_sgi, metadata, hold,
                    (*predicates, f"{note} CPU 1 startup was confirmed"))
            for uncertain in (failed_boot + started + missing_sgi,
                              missing_sgi + failed_boot,
                              "[000000.951121] " + failed_boot + missing_sgi):
                run(uncertain, metadata, hold, predicates, absent=note)
            run(started + text, metadata, hold, absent=note)
            for mutated, witness, diagnosis in (
                    (text, "", "console BREAK injection"),
                    (text.replace("masked=sigint", "masked=none"), hold, "PID 1 signal mask"),
                    (re.sub(r"^ddb: wait pid=[0-9]+ state=blocked waits-for event=uart-rx queued=[0-9]+$", "", text, flags=re.MULTILINE), hold, "peer terminal reader"),
                    (text.replace("workload: peer tty read its 17-byte line", "missing delivery"), hold, "peer terminal delivery"),
                    (text.replace("ddb: stacks roots=", "missing roots="), hold, "migration stack attribution"),
                    (text.replace("workload: busy pair migrated across both cpus with stack handoff intact\n", "") + "workload: busy pair migrated across both cpus with stack handoff intact\n", hold, "snapshot ordering")):
                run(mutated, metadata, witness, diagnosis)
            # GitHub issue #873: each failure names the pid and CPU behind it.
            third = "ddb: stack cpu=2 pid=1 stack=0x0000000040420000..0x0000000040424000 owner=2 record=match"
            run(re.sub(r"^(ddb: stack cpu=1 pid=.*)$", r"\1\n" + third, text, flags=re.MULTILINE),
                metadata, hold, ["migration stack attribution", "  " + third])
            run(re.sub(r"^ddb: bt stop=user-boundary fp=0x.*$", "ddb: bt pid running on no stopped cpu", text, flags=re.MULTILINE),
                metadata, hold, ["late UART backtrace", "  ddb: bt pid running on no stopped cpu", "  ddb: ps pid=1 "])
        else:
            run(text, {**metadata, "generated_end": metadata["generated_start"]}, hold, "validation inputs")
            run(text, {**metadata, "generated_start": 1, "generated_end": 2}, hold, "compiler frame outside")
            run(text.replace("boundary=assembly-bridge", "boundary=user"), metadata, hold, "backtrace root")
            run(text.replace("ddb: stack cpu=1 status=idle", "missing idle"), metadata, hold, "boot idle root")
        run(text + "ddb: intr count cpu=0 intid=2 count=1\n", metadata, hold, "fixture SGI on CPU 0")
        if source == "uart":
            # GitHub issue #830/#920: the fixture's hung-core BREAK stops the
            # masked core (the debug stop's pseudo-NMI). A partial stop, one
            # that entered on the masked core, one that left it out, and none
            # at all are each refused.
            complete = ("ddb: interrupt-safe UART debugger\n"
                        "ddb: world-stop complete mask=0x0000000000000002\n"
                        "ddb: break seq=2 cpu=0 elr=0x000000004000c150 sp_el0=0x00000000bffffdc0\n")
            partial = "ddb: world-stop partial mask=0x0000000000000005; inspection refused\n"
            run(text.replace(complete, partial),
                metadata, hold, "hung-core BREAK: the world stop did not reach the masked cpu 1")
            run(text.replace(complete, complete.replace("cpu=0 elr", "cpu=1 elr")),
                metadata, hold, "hung-core BREAK: entered on the masked cpu")
            run(text.replace(complete, complete.replace("mask=0x0000000000000002", "mask=0x0000000000000004")),
                metadata, hold, "hung-core BREAK: the complete stop did not include cpu 1")
            run(text.replace(complete, ""),
                metadata, hold, "hung-core BREAK: no second DDB entry")
        # GitHub issue #830: the stop mask follows the core that entered, so
        # a capture whose BREAK line names another core refuses the mask.
        run(re.sub(r"^(ddb: break seq=[0-9]+ cpu=)[0-9]+ ", r"\g<1>2 ", text, flags=re.MULTILINE),
            metadata, hold, "world stop acknowledgement")
        # Several independent missing fields must be reported in one invocation.
        run(text.replace("ddb: world-stop complete", "missing stop").replace("ddb: console tx=queued", "missing queue"),
            metadata, hold, ["world stop acknowledgement", "console queued after continue"], external=True)
    report_pass("ddb-qemu capture controls", "live/offline predicates accept both BREAK sources and standalone mmap rollback LF/CRLF; missing requirements, wrong addresses, masks, roots, transport evidence and ordering are refused with their own diagnoses", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
