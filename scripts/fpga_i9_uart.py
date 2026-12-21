#!/usr/bin/env python3
"""Program the Colorlight i9 and wait for a line on its UART (#1631).

fpga_i9_uart.py <tty> <regex> <timeout-s> <log> -- <program command...>

Opens the DAPLink serial port first (the board prints once, right after the
load), then runs the program command, then reads until <regex> matches the
received text or <timeout-s> passes. Everything received goes to <log>.
Exit 0 on a match, 1 on a timeout or a failed program command, 2 on usage.
The caller holds the fpga-i9 lease (scripts/fpga_i9.sh).
"""
import re
import subprocess
import sys
import time

import serial


def main(argv):
    if len(argv) < 7 or argv[5] != "--":
        sys.stderr.write(__doc__)
        return 2
    tty, pattern, timeout, log = argv[1], re.compile(argv[2].encode()), \
        float(argv[3]), argv[4]
    command = argv[6:]
    with serial.Serial(tty, 115200, timeout=0.2) as port, \
            open(log, "wb") as out:
        port.reset_input_buffer()
        prog = subprocess.run(command)
        if prog.returncode != 0:
            print("FAIL fpga-i9: program command exited %d" % prog.returncode)
            return 1
        received = b""
        deadline = time.monotonic() + timeout
        # fixed-deadline: FPGA board boot, not slowed by host load; caller-supplied bound (#1966)
        while time.monotonic() < deadline:
            chunk = port.read(4096)
            if chunk:
                out.write(chunk)
                out.flush()
                received += chunk
                if pattern.search(received):
                    print("OK fpga-i9: UART matched %r (log %s)"
                          % (argv[2], log))
                    return 0
        print("FAIL fpga-i9: no %r on %s within %.0fs; %d bytes received "
              "(log %s)" % (argv[2], tty, timeout, len(received), log))
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
