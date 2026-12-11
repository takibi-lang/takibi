#!/usr/bin/env python3
"""Validate the cold firmware memory map and stage the pinned RPi5 Linux payload."""

import argparse
import ctypes as ct
import hashlib
import json
from pathlib import Path
import struct

MIB = 1 << 20
GIB = 1 << 30
IMAGE_HASH = "8ac089922b736ac3a076d13b85f93a677d5b8df5f8d0a225509e929de1fa8af1"

# The Debug Probe UART on this board is RP1 uart0 (kernel/platform/rpi5/
# uart.tkb, issue #161): CPU 0x1f00030000, RP1 bus address 0xc0_40030000,
# DT alias serial0, Linux ttyAMA0. Takibi and Linux must share it (#1664).
# BCM2712's on-die uart10 (serial10, 0x10_7d001000) is NOT on that cable:
# Linux routed there booted fully and printed nothing, twice.
CONSOLE_ALIAS = "serial0"
CONSOLE_RP1_ADDRESS = 0xC0_40030000
CONSOLE_BOOTARGS = "console=ttyAMA0,115200 rdinit=/init"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class Fdt:
    def __init__(self, source):
        self.lib = ct.CDLL("libfdt.so.1")
        pointer, integer, string = ct.c_void_p, ct.c_int, ct.c_char_p
        signatures = {
            "fdt_check_full": ([pointer, ct.c_size_t], integer),
            "fdt_open_into": ([pointer, pointer, integer], integer),
            "fdt_path_offset": ([pointer, string], integer),
            "fdt_first_subnode": ([pointer, integer], integer),
            "fdt_next_subnode": ([pointer, integer], integer),
            "fdt_get_name": ([pointer, integer, pointer], string),
            "fdt_getprop": ([pointer, integer, string, pointer], pointer),
            "fdt_num_mem_rsv": ([pointer], integer),
            "fdt_get_mem_rsv": ([pointer, integer, pointer, pointer], integer),
            "fdt_setprop": ([pointer, integer, string, pointer, integer], integer),
            "fdt_pack": ([pointer], integer),
        }
        for name, (args, result) in signatures.items():
            function = getattr(self.lib, name)
            function.argtypes = args
            function.restype = result
        require(40 <= len(source) <= MIB, "outside the stub's DTB copy size")
        require(struct.unpack_from(">I", source, 4)[0] == len(source),
                "DTB file does not match firmware totalsize")
        require(self.lib.fdt_check_full(source, len(source)) == 0, "invalid firmware DTB")
        self.blob = ct.create_string_buffer(len(source) + 4096)
        require(self.lib.fdt_open_into(source, self.blob, len(self.blob)) == 0,
                "cannot open firmware DTB")

    def path(self, name):
        return self.lib.fdt_path_offset(self.blob, name.encode())

    def get(self, node, prop, default=None):
        length = ct.c_int()
        address = self.lib.fdt_getprop(self.blob, node, prop.encode(), ct.byref(length))
        if address is None:
            require(length.value == -1, f"cannot read DTB property {prop}")
            return default
        return ct.string_at(address, length.value)

    def nodes(self, parent):
        node = self.lib.fdt_first_subnode(self.blob, parent)
        while node >= 0:
            yield node
            node = self.lib.fdt_next_subnode(self.blob, node)
        require(node == -1, "invalid DTB node list")

    def name(self, node):
        return self.lib.fdt_get_name(self.blob, node, None).decode("ascii")

    def active(self, node):
        return self.get(node, "status") in (None, b"okay\0", b"ok\0")

    def cells(self, node):
        values = [self.get(node, key) for key in ("#address-cells", "#size-cells")]
        require(all(value in (b"\0\0\0\1", b"\0\0\0\2") for value in values),
                "expected explicit one- or two-cell addresses and sizes")
        return [4 * value[-1] for value in values]

    def registers(self, node, cells):
        address, size = cells
        data = self.get(node, "reg", b"")
        stride = address + size
        require(len(data) % stride == 0, f"invalid reg in {self.name(node)}")
        for pos in range(0, len(data), stride):
            yield (int.from_bytes(data[pos:pos + address], "big"),
                   int.from_bytes(data[pos + address:pos + stride], "big"))

    def reserve_map(self):
        count = self.lib.fdt_num_mem_rsv(self.blob)
        require(count >= 0, "invalid DTB reserve map")
        for index in range(count):
            start, size = ct.c_uint64(), ct.c_uint64()
            require(self.lib.fdt_get_mem_rsv(self.blob, index, ct.byref(start),
                                            ct.byref(size)) == 0, "invalid DTB reservation")
            yield start.value, size.value

    def set_chosen(self, key, value):
        node = self.path("/chosen")
        require(node >= 0, "missing firmware /chosen")
        require(self.lib.fdt_setprop(self.blob, node, key.encode(), value, len(value)) == 0,
                f"cannot set /chosen/{key}")

    def pack(self):
        require(self.lib.fdt_pack(self.blob) == 0, "cannot pack Linux DTB")
        return self.blob.raw[:struct.unpack_from(">I", self.blob, 4)[0]]


def extent(name, start, size):
    require(0 <= start < start + size <= (1 << 48), f"invalid extent: {name}")
    return (name, start, start + size)


def overlaps(left, right):
    return left[1] < right[2] and right[1] < left[2]


def check_layout(staged, memory, occupied):
    for index, region in enumerate(staged):
        name, start, end = region
        require(any(lo <= start and end <= hi for _, lo, hi in memory),
                f"{name} is outside a single usable firmware RAM bank")
        for other in occupied + staged[:index]:
            require(not overlaps(region, other), f"{name} overlaps {other[0]}")


def firmware_memory(fdt):
    compatible = fdt.get(0, "compatible", b"").split(b"\0")
    require(b"raspberrypi,5-model-b" in compatible and b"brcm,bcm2712" in compatible,
            "expected a BCM2712 Raspberry Pi 5 Model B DTB")
    cpus = fdt.path("/cpus")
    psci = fdt.path("/psci")
    require(cpus >= 0 and psci >= 0 and fdt.get(psci, "method") == b"smc\0",
            "missing firmware PSCI/SMC")
    active = [n for n in fdt.nodes(cpus) if fdt.active(n) and
              fdt.get(n, "device_type") == b"cpu\0"]
    require(len(active) == 4 and all(fdt.get(n, "enable-method") == b"psci\0" for n in active),
            "expected four enabled PSCI CPUs")

    cells = fdt.cells(0)
    memory = [extent(fdt.name(n), start, size)
              for n in fdt.nodes(0)
              if fdt.active(n) and fdt.get(n, "device_type") == b"memory\0"
              for start, size in fdt.registers(n, cells)]
    require(memory, "missing firmware memory banks")
    occupied = [extent("FDT reserve map", start, size) for start, size in fdt.reserve_map()]
    reserved = fdt.path("/reserved-memory")
    if reserved >= 0:
        require(fdt.get(reserved, "ranges") == b"" and fdt.cells(reserved) == cells,
                "unsupported reserved-memory translation")
        for node in fdt.nodes(reserved):
            if not fdt.active(node):
                continue
            for start, size in fdt.registers(node, cells):
                prefix = "reusable " if fdt.get(node, "reusable") is not None else ""
                occupied.append(extent(prefix + fdt.name(node), start, size))
    return memory, occupied


def check_firmware_retention(occupied, extra):
    # A staging exclusion alone would still let Linux allocate firmware RAM.
    required = [extent("low TF-A", 0, 0x80000)]
    required.extend(extent(name, start, size) for name, start, size in extra)
    for name, start, end in required:
        for label, lo, hi in sorted(occupied, key=lambda region: region[1]):
            if not label.startswith("reusable ") and lo <= start < hi:
                start = hi
        require(start >= end, f"Linux DTB does not retain {name}")


def review_capture(args):
    require((args.observation is None) == (args.review is None),
            "a launch needs both an observation and a firmware review")
    if args.review is None:
        return None
    review = json.loads(args.review.read_text())
    require(isinstance(review, dict), "firmware review must be an object")
    require(review.get("observation_sha256") ==
            digest((args.observation / "capture.sha256").read_bytes()),
            "review does not match this observation manifest")
    for name in ("cold.dtb", "peer-state.txt", "resident-stub.img", "swd.log"):
        recorded = f"{digest((args.observation / name).read_bytes())}  {name}"
        require(recorded in (args.observation / "capture.sha256").read_text().splitlines(),
                f"observation hash mismatch: {name}")
    require(review.get("reservations_sha256") == digest(args.live_reservations.read_bytes()),
            "review does not match the live reservation list")
    for key in ("cold_power_cycle", "resident_firmware", "psci_off_and_hold",
                "entry_state_and_coherency", "dma_quiescence", "memory_and_serial"):
        require(isinstance(review.get(key), str) and review[key].strip(),
                f"missing live firmware review: {key}")
    require(isinstance(review.get("linux_retained_ranges"), list),
            "missing Linux retained firmware ranges")
    return review


def select_console(fdt, alias):
    """Return /chosen stdout-path and bootargs for the Debug Probe UART."""
    require(alias == CONSOLE_ALIAS,
            f"serial alias {alias} is not this board's Debug Probe UART: use "
            f"{CONSOLE_ALIAS} (RP1 uart0, ttyAMA0, the UART Takibi uses; "
            "serial10 is BCM2712 uart10, not wired to the probe, #161/#1664)")
    alias_node = fdt.path("/aliases")
    require(alias_node >= 0, "missing DTB aliases")
    path = fdt.get(alias_node, alias)
    require(path and path.endswith(b"\0"), f"missing serial alias {alias}")
    name = path[:-1].decode("ascii")
    uart = fdt.path(name)
    compatible = fdt.get(uart, "compatible", b"").split(b"\0") if uart >= 0 else []
    require(uart >= 0 and fdt.active(uart) and
            (b"arm,pl011-axi" in compatible or b"arm,pl011" in compatible),
            f"{alias} ({name}) does not name an enabled PL011")
    reg = fdt.get(uart, "reg", b"")
    require("/rp1/" in name and len(reg) >= 8 and
            int.from_bytes(reg[:8], "big") == CONSOLE_RP1_ADDRESS,
            f"{alias} ({name}) is not RP1 uart0 at {CONSOLE_RP1_ADDRESS:#x}")
    return (f"{alias}:115200n8\0".encode("ascii"),
            f"{CONSOLE_BOOTARGS}\0".encode("ascii"))


def build(args):
    review = review_capture(args)
    source = args.dtb.read_bytes()
    require(digest(source) == args.capture_sha256, "firmware DTB hash differs from capture")
    fdt = Fdt(source)
    memory, occupied = firmware_memory(fdt)
    if review is not None:
        check_firmware_retention(occupied, review["linux_retained_ranges"])
    chosen = fdt.path("/chosen")
    require(chosen >= 0 and all(fdt.get(chosen, key) is None for key in
                                ("linux,usable-memory-range", "linux,elfcorehdr")),
            "unexpected crash-kernel constraints in firmware /chosen")
    occupied.append(extent("low firmware, resident stub and its DTB copy", 0, 2 * MIB))
    for name, start, size in json.loads(args.live_reservations.read_text()):
        occupied.append(extent(name, start, size))
    image = args.image.read_bytes()
    require(digest(image) == IMAGE_HASH, "expected pinned raw RPi5 Linux 6.18.60-v8-16k+ Image")
    offset, image_size, flags = struct.unpack_from("<QQQ", image, 8)
    require(image[56:60] == b"ARMd" and flags == 12 and image_size >= len(image),
            "unexpected pinned arm64 Image header")
    require(args.image_base % (2 * MIB) == 0, "Image base must align to 2 MiB")
    entry = args.image_base + offset
    initrd = args.initrd.read_bytes()
    require(initrd.startswith(b"070701") and 0 < len(initrd) <= 4 * MIB,
            "expected the bounded uncompressed newc RAM init")
    require(args.initrd_address % 16384 == 0, "initramfs address must align to 16 KiB")
    require(args.dtb_address % (2 * MIB) == 0, "DTB address must align to 2 MiB")
    require(args.helper_address % 16384 == 0, "cache helper must align to 16 KiB")

    # Reserve the DTB's entire potential mapping block when checking its attributes.
    staged = [extent("Image including BSS", entry, image_size),
              extent("initramfs", args.initrd_address, len(initrd)),
              extent("DTB mapping block", args.dtb_address, 2 * MIB),
              extent("cache helper scratch", args.helper_address, 16384)]
    check_layout(staged, memory, occupied)
    low = min(entry, args.initrd_address)
    high = max(entry + image_size, args.initrd_address + len(initrd))
    require(high <= (low // GIB) * GIB + 32 * GIB, "Image/initramfs exceed shared boot window")
    stdout_path, bootargs = select_console(fdt, args.serial_alias)
    fdt.set_chosen("stdout-path", stdout_path)
    fdt.set_chosen("bootargs", bootargs)
    fdt.set_chosen("linux,initrd-start", struct.pack(">Q", args.initrd_address))
    fdt.set_chosen("linux,initrd-end", struct.pack(">Q", args.initrd_address + len(initrd)))
    linux_dtb = fdt.pack()
    require(len(linux_dtb) <= 2 * MIB, "Linux DTB exceeds the protocol limit")

    args.out.mkdir()
    report = {
        "capture_sha256": digest(source),
        "memory": memory, "occupied": occupied, "staged": staged,
        "helper_address": args.helper_address,
        "files": {
            "Image": {"address": entry, "size": len(image), "sha256": digest(image)},
            "linux.dtb": {"address": args.dtb_address, "size": len(linux_dtb),
                          "sha256": digest(linux_dtb)},
            "initramfs.cpio": {"address": args.initrd_address, "size": len(initrd),
                               "sha256": digest(initrd)},
        },
    }
    for name, data in (("Image", image), ("linux.dtb", linux_dtb), ("initramfs.cpio", initrd)):
        (args.out / name).write_bytes(data)
    (args.out / "layout.json").write_text(json.dumps(report, indent=2) + "\n")
    if args.review is not None:
        lines = ["# Addresses checked against the captured firmware map.",
                 f"set helper {args.helper_address:#x}",
                 f"set fdt_addr {args.dtb_address:#x}",
                 f"set fdt_end {args.dtb_address + len(linux_dtb):#x}",
                 f"set image_addr {entry:#x}",
                 f"set image_end {entry + len(image):#x}",
                 f"set initrd_addr {args.initrd_address:#x}",
                 f"set initrd_end {args.initrd_address + len(initrd):#x}",
                 "set payloads {"]
        for name, payload in report["files"].items():
            lines.append(f'    {{{name} {payload["address"]:#x}}}')
        lines += [f"    {{publish.bin {args.helper_address:#x}}}", "}"]
        (args.out / "launch-layout.cfg").write_text("\n".join(lines) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("dtb", "image", "initrd", "live-reservations", "out"):
        parser.add_argument(f"--{key}", type=Path, required=True)
    for key in ("image-base", "initrd-address", "dtb-address", "helper-address"):
        parser.add_argument(f"--{key}", type=lambda value: int(value, 0), required=True)
    parser.add_argument("--observation", type=Path)
    parser.add_argument("--review", type=Path)
    parser.add_argument("--capture-sha256", required=True)
    parser.add_argument("--serial-alias", default=CONSOLE_ALIAS,
                        help=f"must be {CONSOLE_ALIAS}; any other alias is refused")
    args = parser.parse_args()
    try:
        build(args)
    except (OSError, ValueError, TypeError, struct.error) as error:
        parser.exit(1, f"rpi5-linux-swd: {error}\n")


if __name__ == "__main__":
    main()
