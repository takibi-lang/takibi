#!/usr/bin/env python3
"""Controls for check_ns16550_lsr_reads.py (GitHub issue #1940): a second
LSR read in the driver or in a test file, and an accessor without its
read, must be refused."""
from check_ns16550_lsr_reads import controls
from pass_line import report_pass

if __name__ == "__main__":
    report_pass("ns16550-lsr controls", "a second LSR read and an empty accessor are refused", cases=controls())
