#!/usr/bin/env python3
"""Every ns16550 LSR read goes through uart_lsr_read (GitHub issue #1940).

Reading LSR clears BI. kernel/drivers/serial/ns16550.tkb keeps a BI that a
TX-side read consumes in uart_break_latch, but only for reads made by
uart_lsr_read. This refuses any other `.lsr` access in the maintained
.tkb sources (kernel/, linux_user/): another read would clear BI without
latching it and lose the BREAK that enters DDB. A write is refused too:
nothing writes LSR, and a planted one would need its own review.

The scan is textual: it sees `.lsr` after any expression, so a renamed
handle is covered, and it does not see an LSR reached by a raw pointer
offset (none exists; check_register_offsets.py pins the field). Controls
(--controls) plant a second read in a copy and require the refusal.
"""
import os
import re
import sys

from pass_line import report_pass

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DRIVER = "kernel/drivers/serial/ns16550.tkb"
ACCESSOR = "fn uart_lsr_read() -> u8 {"
FIELD = re.compile(r"\.lsr\b")


def strip_comment(line):
    return line.split("//", 1)[0]


def problems(sources):
    """sources: {relative path: text}. Returns (problems, accessor reads)."""
    found = []
    accessor_reads = 0
    for path in sorted(sources):
        inside = False
        depth = 0
        for number, raw in enumerate(sources[path].splitlines(), 1):
            line = strip_comment(raw)
            if path == DRIVER and raw.startswith(ACCESSOR):
                inside = True
                depth = 0
            hits = len(FIELD.findall(line))
            if inside:
                accessor_reads += hits
            elif hits:
                found.append(f"{path}:{number}: LSR accessed outside uart_lsr_read")
            if inside:
                depth += line.count("{") - line.count("}")
                if depth <= 0:
                    inside = False
    if accessor_reads != 1:
        found.append(f"{DRIVER}: uart_lsr_read reads LSR {accessor_reads} times, want 1")
    return found, accessor_reads


def sources():
    result = {}
    for top in ("kernel", "linux_user"):
        for directory, _dirs, files in os.walk(os.path.join(ROOT, top)):
            for name in files:
                if name.endswith(".tkb"):
                    full = os.path.join(directory, name)
                    with open(full, encoding="utf-8") as handle:
                        result[os.path.relpath(full, ROOT)] = handle.read()
    return result


def controls():
    tree = sources()
    ran = 0
    plants = [
        (DRIVER, "fn uart_tx_busy() -> bool {\n    return (uart_lsr_read() & LSR_TEMT) == 0;",
         "fn uart_tx_busy() -> bool {\n    return (uart.lsr & LSR_TEMT) == 0;"),
        ("kernel/tests/riscv32_bare/console_test.tkb", "let status: u8 = uart_line_status();",
         "let status: u8 = uart.lsr;"),
    ]
    for path, before, after in plants:
        ran += 1
        if before not in tree[path]:
            raise SystemExit(f"FAIL ns16550-lsr controls: anchor gone in {path}")
        planted = dict(tree)
        planted[path] = tree[path].replace(before, after, 1)
        found, _ = problems(planted)
        if not any(path in item for item in found):
            raise SystemExit(f"FAIL ns16550-lsr controls: planted read in {path} accepted")
    ran += 1
    planted = dict(tree)
    planted[DRIVER] = tree[DRIVER].replace("    let status: u8 = uart.lsr;\n", "    let status: u8 = 0;\n", 1)
    found, _ = problems(planted)
    if not any("want 1" in item for item in found):
        raise SystemExit("FAIL ns16550-lsr controls: accessor without its read accepted")
    report_pass("ns16550-lsr controls", "a second LSR read and an empty accessor are refused", cases=ran)


def main():
    if sys.argv[1:] == ["--controls"]:
        controls()
        return 0
    tree = sources()
    found, reads = problems(tree)
    if found:
        for item in found:
            print("FAIL ns16550-lsr: " + item)
        return 1
    report_pass("ns16550-lsr", "LSR is read only by uart_lsr_read", files=len(tree), reads=reads)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
