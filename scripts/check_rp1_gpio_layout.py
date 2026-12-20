#!/usr/bin/env python3
"""RP1 GPIO register offsets and fan pin bits follow the RP1 bank layout.

GitHub issue #1827. RP1's 54 GPIOs sit in three banks of 28, 6 and 20 pins
(GPIO0-27, GPIO28-33, GPIO34-53), each bank a 0x4000-byte window in the
IO_BANK (ctrl), RIO and PADS blocks. The first fan tachometer read GPIO29
as bank 0 bit 29 and its pad at 0x78; bank 0 has no pin 29, so the read was
constant and the board's tach count stayed 0 rpm for every poll.

Checked, over kernel/drivers/net/rp1_gem.tkb and
kernel/platform/rpi5/fan.tkb:

1. Rp1GpioCtrlRegs `gpioN_ctrl` sits at bank(N) * 0x4000 + 8 * index + 4.
2. Rp1GpioPadsRegs `gpioN` sits at bank(N) * 0x4000 + 4 + 4 * index.
3. Rp1GpioRioRegs `bankK_<out|oe|sync_in>[_xor|_set|_clr]` sits at
   K * 0x4000 + {0, 4, 8} + {0, 0x1000, 0x2000, 0x3000}.
4. Each fan pin bit constant in PINS equals 1 << index of its pin, and every
   fan.tkb line that names it with a RIO field names that pin's bank.

Lexical: a field whose name does not follow these spellings is an error,
so a new RP1 GPIO field must be named by its pin or bank.

Controls: scripts/check_rp1_gpio_layout_controls.py.
"""

import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import code_only

ROOT = pathlib.Path(__file__).resolve().parent.parent
GEM = "kernel/drivers/net/rp1_gem.tkb"
FAN = "kernel/platform/rpi5/fan.tkb"
BANKS = ((0, 28), (28, 6), (34, 20))  # (first GPIO, pin count)
BANK_STRIDE = 0x4000
RIO_REGS = {"out": 0x0, "oe": 0x4, "sync_in": 0x8}
RIO_ALIASES = {"": 0x0, "_xor": 0x1000, "_set": 0x2000, "_clr": 0x3000}
# fan.tkb bit constant -> RP1 GPIO number (board DTB, #1666 and #1827).
PINS = {"RPI5_FAN_TACH_BIT": 29, "RPI5_FAN_GPIO_BIT": 45}

FIELD_RE = re.compile(r"^\s*(\w+)\s*:\s*u32\s+at\s+(0x[0-9A-Fa-f]+|\d+)\s*;")


def bank_of(gpio):
    for bank, (first, count) in enumerate(BANKS):
        if first <= gpio < first + count:
            return bank, gpio - first
    return None


def struct_fields(text, name):
    start = text.find("io struct " + name + " {")
    if start < 0:
        return None
    end = text.find("}", start)
    fields = []
    for line in text[start:end].splitlines()[1:]:
        match = FIELD_RE.match(line)
        if match:
            fields.append((match.group(1), int(match.group(2), 0)))
    return fields


def layout_problems(gem):
    problems = []
    count = 0
    for struct, expect in (
            ("Rp1GpioCtrlRegs", ctrl_offset),
            ("Rp1GpioPadsRegs", pad_offset),
            ("Rp1GpioRioRegs", rio_offset)):
        fields = struct_fields(gem, struct)
        if not fields:
            problems.append(f"{GEM}: io struct {struct} not found or empty")
            continue
        for field, offset in fields:
            count += 1
            want = expect(field)
            if want is None:
                problems.append(f"{GEM}: {struct}.{field}: name does not "
                                "follow the RP1 bank spelling")
            elif want != offset:
                problems.append(f"{GEM}: {struct}.{field} at {offset:#x}, "
                                f"RP1 layout puts it at {want:#x}")
    return problems, count


def ctrl_offset(field):
    match = re.fullmatch(r"gpio(\d+)_ctrl", field)
    place = match and bank_of(int(match.group(1)))
    return place and place[0] * BANK_STRIDE + 8 * place[1] + 4


def pad_offset(field):
    match = re.fullmatch(r"gpio(\d+)", field)
    place = match and bank_of(int(match.group(1)))
    return place and place[0] * BANK_STRIDE + 4 + 4 * place[1]


def rio_offset(field):
    match = re.fullmatch(r"bank([0-2])_(out|oe|sync_in)(_xor|_set|_clr)?", field)
    if not match:
        return None
    return (int(match.group(1)) * BANK_STRIDE + RIO_REGS[match.group(2)] +
            RIO_ALIASES[match.group(3) or ""])


def fan_problems(fan):
    problems = []
    uses = 0
    for name, gpio in PINS.items():
        bank, index = bank_of(gpio)
        match = re.search(r"const " + name + r": u32 = (0x[0-9A-Fa-f]+|\d+);", fan)
        if not match:
            problems.append(f"{FAN}: {name} not defined")
            continue
        if int(match.group(1), 0) != 1 << index:
            problems.append(f"{FAN}: {name} = {match.group(1)}, GPIO{gpio} "
                            f"is bank {bank} bit {index} ({1 << index:#x})")
        for number, line in enumerate(code_only(fan).splitlines(), 1):
            if name not in line:
                continue
            for used in re.findall(r"rp1_gpio_rio\.bank(\d)_", line):
                uses += 1
                if int(used) != bank:
                    problems.append(f"{FAN}:{number}: {name} (GPIO{gpio}) "
                                    f"used with RIO bank {used}, not {bank}")
    return problems, uses


def check(gem, fan):
    problems, fields = layout_problems(gem)
    more, uses = fan_problems(fan)
    return problems + more, fields, uses


def main():
    gem = (ROOT / GEM).read_text(encoding="ascii")
    fan = (ROOT / FAN).read_text(encoding="ascii")
    problems, fields, uses = check(gem, fan)
    for problem in problems:
        print("ERROR: " + problem, file=sys.stderr)
    if problems:
        return 1
    report_pass("rp1-gpio-layout",
                f"{fields} RP1 GPIO fields and {uses} fan pin uses match the bank layout",
                fields=fields, uses=uses)
    return 0


if __name__ == "__main__":
    sys.exit(main())
