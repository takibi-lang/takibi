#!/usr/bin/env python3
"""Controls for check_rp1_gpio_layout.py (GitHub issue #1827)."""

import pathlib

import check_rp1_gpio_layout as check
from control_patch import replace_once
from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent


def main():
    gem = (ROOT / check.GEM).read_text(encoding="ascii")
    fan = (ROOT / check.FAN).read_text(encoding="ascii")
    controls = []

    problems, fields, uses = check.check(gem, fan)
    assert problems == [], problems
    assert fields > 0 and uses > 0
    controls.append("current tree")

    def refused(new_gem, new_fan, needle):
        found, _, _ = check.check(new_gem, new_fan)
        assert any(needle in p for p in found), (needle, found)

    # The #1827 defect: GPIO29 taken as bank 0 bit 29, pad at 0x78.
    refused(replace_once(gem, "gpio29: u32 at 0x4008;", "gpio29: u32 at 0x0078;"),
            fan, "Rp1GpioPadsRegs.gpio29 at 0x78")
    controls.append("bank-0 pad offset for GPIO29")
    refused(gem, replace_once(fan, "RPI5_FAN_TACH_BIT: u32 = 0x2;",
                              "RPI5_FAN_TACH_BIT: u32 = 0x20000000;"),
            "GPIO29 is bank 1 bit 1")
    controls.append("bank-0 bit for GPIO29")
    refused(gem, fan.replace("rp1_gpio_rio.bank1_sync_in & RPI5_FAN_TACH_BIT",
                             "rp1_gpio_rio.bank0_sync_in & RPI5_FAN_TACH_BIT"),
            "used with RIO bank 0, not 1")
    controls.append("tach read from RIO bank 0")
    refused(gem, replace_once(fan, "rp1_gpio_rio.bank2_out_clr = RPI5_FAN_GPIO_BIT;",
                              "rp1_gpio_rio.bank1_out_clr = RPI5_FAN_GPIO_BIT;"),
            "RPI5_FAN_GPIO_BIT (GPIO45) used with RIO bank 1")
    controls.append("fan drive in the wrong bank")
    refused(replace_once(gem, "gpio45_ctrl: u32 at 0x805C;", "gpio45_ctrl: u32 at 0x8058;"),
            fan, "gpio45_ctrl at 0x8058")
    controls.append("ctrl status/ctrl confusion")
    refused(replace_once(gem, "bank2_oe_set: u32 at 0xA004;", "bank2_oe_set: u32 at 0x9004;"),
            fan, "bank2_oe_set at 0x9004")
    controls.append("RIO xor alias taken for set")
    refused(replace_once(gem, "bank2_out: u32 at 0x8000;", "fan_out: u32 at 0x8000;"),
            fan, "name does not follow")
    controls.append("unnamed field")
    refused(gem, replace_once(fan, "const RPI5_FAN_TACH_BIT", "const RPI5_FAN_TACK_BIT"),
            "RPI5_FAN_TACH_BIT not defined")
    controls.append("renamed pin constant")
    # A comment naming the wrong bank is not a use.
    problems, _, _ = check.check(gem, fan + "\n// rp1_gpio_rio.bank0_sync_in & RPI5_FAN_TACH_BIT\n")
    assert problems == [], problems
    controls.append("comment is not a use")

    report_pass("rp1-gpio-layout-controls",
                f"{len(controls)} controls: " + ", ".join(controls),
                controls=len(controls))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
