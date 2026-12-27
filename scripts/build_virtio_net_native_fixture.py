#!/usr/bin/env python3
"""Copy the real virtio-net driver for a native, deterministic policy fixture.

Only the IRQ handler's AArch64 SEV builtin is replaced by a no-op provider:
AMD64 has no interrupt_notify lowering. The fixture never calls this handler;
clock and device-written RAM are controlled by the native support file. Every
submission, completion, timeout and queue-disable statement stays verbatim.

The import of the interrupt line's operations becomes an import of
linux_user/virtio_net_tx/irq_line_stub.tkb, which declares the ones the driver
calls; they do nothing.

The occupancy import is dropped too: it reaches AArch64 kernel files, and the
driver needs only the MachineStopped name for DDB's look (#1164), which the
fixture never calls. The native support file declares that name.

So are the copy of received bytes to a user (net_rx_copy_to_user, #1841) and
the two kernel files it reaches: the fixture has no user memory.

One call is added to virtio_queue_setup: the fixture notes the queue_driver
registers there, and its virtio_fixture_avail_idx reads avail.idx from memory,
as the device does (#2550).
"""
import argparse
from pathlib import Path

from layout_text import AnchorCountError, layout_replace_once


SHADOW_READERS = """
// The shadows, read-only, for the native fixture's checks
// (linux_user/virtio_net_tx).
struct VirtioNetShadows {
    rx_used_seen: VirtioRingIndex;
    tx_used_seen: VirtioRingIndex;
    rx_avail_idx: VirtioRingIndex;
    tx_avail_idx: VirtioRingIndex;
}
fn virtio_net_shadows(r: borrow NetRxCanAcquire[net]) -> VirtioNetShadows {
    let mut v: VirtioNetShadows = {
        r.rx_used_seen, r.tx_used_seen, virtio_fixture_avail_idx(0),
        virtio_fixture_avail_idx(1)
    };
    return v;
}
fn virtio_net_rx_slot(r: borrow NetRxCanAcquire[net], index: {0..<8 as usize}) -> usize {
    return r.rx_desc_pkt.slot[index] as usize;
}
fn virtio_net_packet_shadows(p: borrow NetPacket[pb, po, net]) -> VirtioNetShadows {
    return virtio_net_shadows(p.ready);
}
"""


QUEUE_READY = "    virtio_transport_enable_queue(VirtioDevice::Net);\n"
AVAIL_NOTE = "    virtio_fixture_note_avail(queue);\n"


USER_COPY_IMPORTS = '''use "kernel/kernel/process.tkb";
use "kernel/mm/user_memory.tkb";
'''
USER_COPY_BEGIN = "// Keep the initialization requirement on the exact retained owner:"
USER_COPY_END = "fn net_rx_restore("


def note_avail(source):
    """The driver with a call of virtio_fixture_note_avail, which the fixture's
    support file defines beside virtio_fixture_avail_idx, once a queue's registers are written."""
    try:
        return layout_replace_once(source, QUEUE_READY, QUEUE_READY + AVAIL_NOTE)
    except AnchorCountError:
        raise SystemExit("virtio-net fixture: expected exactly one queue_ready anchor") from None


def without_user_copy(source):
    begin, end = source.find(USER_COPY_BEGIN), source.find(USER_COPY_END)
    if source.count(USER_COPY_BEGIN) != 1 or source.count(USER_COPY_END) != 1 \
            or not begin < source.find("inline fn net_rx_copy_to_user(") < end:
        raise SystemExit("virtio-net native fixture: expected the user copy just before net_rx_restore")
    source = source[:begin] + source[end:]
    try:
        return layout_replace_once(source, USER_COPY_IMPORTS, "")
    except AnchorCountError:
        raise SystemExit("virtio-net native fixture: expected exactly one pair of user copy imports") from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    source = args.source.read_text()
    try:
        source = layout_replace_once(source, "    interrupt_notify();", "    virtio_fixture_notify();")
    except AnchorCountError:
        raise SystemExit("virtio-net native fixture: expected exactly one IRQ notify anchor") from None
    try:
        source = layout_replace_once(source, 'use "kernel/lib/occupancy.tkb";\n', "")
    except AnchorCountError:
        raise SystemExit("virtio-net native fixture: expected exactly one occupancy import") from None
    try:
        source = layout_replace_once(
            source, 'use "kernel/arch/@/kernel/irq_line.tkb";\n',
            'use "linux_user/virtio_net_tx/irq_line_stub.tkb";\n')
    except AnchorCountError:
        raise SystemExit("virtio-net native fixture: expected exactly one interrupt line import") from None
    source = note_avail(source)
    source = without_user_copy(source)
    # GitHub issue #1416: the ring shadows are the capability's private
    # fields; the fixture's checks read them through these, which only the
    # driver's own file (this copy) can define.
    source += SHADOW_READERS
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(source)


if __name__ == "__main__":
    main()
