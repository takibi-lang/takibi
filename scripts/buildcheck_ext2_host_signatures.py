#!/usr/bin/env python3
"""Compare ext2_host's stand-ins with both maintained kernel declarations."""

import sys

import call_graph_table
from pass_line import report_pass

HOST = "linux_user/ext2_host/host_support.tkb"
RAM_DISK = "linux_user/ext2_host/ram_disk.tkb"
VIRTIO = "kernel/drivers/block/virtio_blk.tkb"
WORKLOAD = "kernel/kernel/workload_evidence.tkb"
QEMU_DISK = "kernel/platform/qemu/usb_disk_absent.tkb"
RPI5_DISK = "kernel/platform/rpi5/usb_xhci.tkb"
# Explicit provider paths keep a same-named utility from satisfying the check.
PROVIDERS = (
    ("cpu_id", HOST, "kernel/platform/qemu/boot.tkb", "kernel/platform/rpi5/boot.tkb"),
    ("virtio_blk_capacity_sectors", HOST, VIRTIO, VIRTIO),
    ("virtio_blk_read_block", HOST, VIRTIO, VIRTIO),
    ("virtio_blk_write_block", HOST, VIRTIO, VIRTIO),
    ("workload_profile_note_block_read", HOST, WORKLOAD, WORKLOAD),
    ("workload_profile_note_block_write", HOST, WORKLOAD, WORKLOAD),
    ("disk_status", RAM_DISK, QEMU_DISK, RPI5_DISK),
    ("disk_read_sectors", RAM_DISK, QEMU_DISK, RPI5_DISK),
    ("disk_write_sectors", RAM_DISK, QEMU_DISK, RPI5_DISK),
)
TARGETS = ("native", "qemu", "rpi5")


def signature(rows, target, file, name):
    matches = [row for row in rows if (row["file"], row["name"]) == (file, name)]
    where = f"{target}: {file}::{name}"
    if len(matches) != 1:
        raise ValueError(f"{where}: expected one declaration, found {len(matches)}")
    row = matches[0]
    params = []
    for param in row["params"]:
        formal, separator, ty = param.partition(": ")
        if not (formal and separator and ty):
            raise ValueError(f"{where}: malformed parameter {param!r}")
        params.append(ty)
    if not row["returns"] or not row["declared"]:
        raise ValueError(f"{where}: missing return type or effect declaration")
    # The hosted bodies neither issue MMIO nor wait on a device. Only the
    # declared function contract, not body-inferred effects, must agree.
    return tuple(params), row["returns"], row["declared"]


def problems(tables):
    failures = []
    for name, *files in PROVIDERS:
        native, *kernels = [signature(rows, target, file, name)
                            for rows, target, file in zip(tables, TARGETS, files, strict=True)]
        for target, file, expected in zip(TARGETS[1:], files[1:], kernels, strict=True):
            if native != expected:
                failures.append(f"{name} ({files[0]} vs {target}: {file}): "
                                f"native signature {native!r} differs from {expected!r}")
    return failures


def main(argv):
    if len(argv) != len(TARGETS):
        print("usage: buildcheck_ext2_host_signatures.py NATIVE.tsv QEMU.tsv RPI5.tsv", file=sys.stderr)
        return 2
    try:
        failures = problems([call_graph_table.read(path) for path in argv])
    except (OSError, ValueError, call_graph_table.TableError) as error:
        failures = [str(error)]
    if failures:
        for problem in failures:
            print(f"FAIL ext2-host-signatures: {problem}", file=sys.stderr)
        return 1
    report_pass("ext2-host-signatures", "native declarations agree with both kernel targets",
                functions=len(PROVIDERS))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
