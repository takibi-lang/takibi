#!/usr/bin/env python3
"""Controls for the RPi5 Linux SWD console choice (GitHub issues #1664, #1665).

The first board run launched Linux with stdout-path serial10 (BCM2712's
on-die uart10). Linux booted and printed nothing: the Debug Probe's UART on
this board is RP1 uart0 (serial0, ttyAMA0), the UART Takibi drives
(kernel/platform/rpi5/uart.tkb, #161). The planner now refuses every alias
but serial0 and checks that serial0 really is RP1 uart0. These cases run
select_console on fake DTB trees shaped like the captured firmware DTB, and
tie its constants to the kernel's device map and the Makefile's SWD speed.
"""

import re
import sys
from pathlib import Path

from pass_line import CaseCount, report_pass
import prepare_rpi5_linux_swd as planner

ROOT = Path(__file__).resolve().parent.parent
DEVICE_MAP = ROOT / "kernel" / "platform" / "rpi5" / "device_map.tkb"
LAUNCH = ROOT / "scripts" / "rpi5_linux_swd.sh"
MAKEFILE = ROOT / "Makefile"

CASES = CaseCount()

RP1_UART0 = "/axi/pcie@1000120000/rp1/serial@30000"
UART10 = "/soc@107c000000/serial@7d001000"


class FakeFdt:
    """The calls select_console makes, over a dict of node properties."""

    def __init__(self, aliases, nodes):
        self.paths = ["/aliases"] + list(nodes)
        self.props = {"/aliases": {k: v.encode() + b"\0" for k, v in aliases.items()}}
        self.props.update(nodes)

    def path(self, name):
        return self.paths.index(name) if name in self.paths else -1

    def get(self, node, prop, default=None):
        return self.props[self.paths[node]].get(prop, default)

    def active(self, node):
        return self.get(node, "status") in (None, b"okay\0", b"ok\0")


def board(**override):
    """The captured cold.dtb's serial0/serial10 shape, with overrides."""
    rp1 = {"compatible": b"arm,pl011-axi\0", "status": b"okay\0",
           "reg": bytes.fromhex("000000c040030000" "0000000000000100")}
    soc = {"compatible": b"arm,pl011-axi\0arm,pl011\0arm,primecell\0",
           "status": b"okay\0", "reg": bytes.fromhex("7d00100000000200")}
    rp1.update(override.pop("rp1", {}))
    aliases = {"serial0": RP1_UART0, "serial10": UART10}
    aliases.update(override.pop("aliases", {}))
    return FakeFdt(aliases, {RP1_UART0: rp1, UART10: soc})


def outcome(fdt, alias):
    CASES.note()
    try:
        return planner.select_console(fdt, alias), ""
    except ValueError as error:
        return None, str(error)


def refused(fdt, alias, needle, what):
    result, message = outcome(fdt, alias)
    if result is not None or needle not in message:
        sys.exit(f"FAIL rpi5-linux-console: {what} accepted or refused for "
                 f"another reason: {result} {message!r}")


def main() -> None:
    result, message = outcome(board(), "serial0")
    if result != (b"serial0:115200n8\0", b"console=ttyAMA0,115200 rdinit=/init\0"):
        sys.exit(f"FAIL rpi5-linux-console: board-shaped serial0 not selected: "
                 f"{result} {message}")
    refused(board(), "serial10", "serial10 is BCM2712 uart10", "serial10")
    refused(board(aliases={"serial0": UART10}), "serial0", "is not RP1 uart0",
            "serial0 aliased to uart10")
    refused(board(rp1={"status": b"disabled\0"}), "serial0", "enabled PL011",
            "disabled RP1 uart0")
    refused(board(rp1={"compatible": b"snps,dw-apb-uart\0"}), "serial0",
            "enabled PL011", "non-PL011 serial0")
    refused(board(rp1={"reg": bytes.fromhex("000000c040034000" "0000000000000100")}),
            "serial0", "is not RP1 uart0", "RP1 uart1 as serial0")

    # One recorded address: the planner's RP1 bus address and the kernel's
    # CPU address are the same RP1 uart0 offset in the same RP1 window.
    found = re.search(r"const RPI5_RP1_UART0_BASE: usize = (0x[0-9A-Fa-f]+);",
                      DEVICE_MAP.read_text(encoding="ascii"))
    if found is None:
        sys.exit("FAIL rpi5-linux-console: RPI5_RP1_UART0_BASE not found")
    cpu = int(found.group(1), 16)
    bus = planner.CONSOLE_RP1_ADDRESS
    if (cpu, bus & 0xFFFFFFFF) != (0x1F_0003_0000, 0x4003_0000) or bus >> 32 != 0xC0:
        sys.exit(f"FAIL rpi5-linux-console: kernel UART {cpu:#x} and planner "
                 f"{bus:#x} disagree on RP1 uart0")

    # #1665: the launch's default SWD speed is the Makefile's validated one.
    make = re.search(r"^RPI5_SWD_SPEED \?= (\d+)$",
                     MAKEFILE.read_text(encoding="utf-8"), re.M)
    launch = re.search(r"\$\{RPI5_SWD_SPEED:-(\d+)\}", LAUNCH.read_text(encoding="ascii"))
    if make is None or launch is None or make.group(1) != launch.group(1):
        sys.exit("FAIL rpi5-linux-console: rpi5_linux_swd.sh's default SWD speed "
                 "differs from the Makefile's RPI5_SWD_SPEED")
    report_pass("rpi5-linux-console",
                "serial0 = RP1 uart0 selected with console=ttyAMA0; serial10, a "
                "repointed, disabled, non-PL011 or wrong-offset serial0 refused; "
                "address and SWD speed agree with the kernel and Makefile",
                cases=CASES.ran)


if __name__ == "__main__":
    main()
