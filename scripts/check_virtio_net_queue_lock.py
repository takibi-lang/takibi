#!/usr/bin/env python3
"""The net driver reaches its queues under the device lock in three fixed ways.

A receive and a refill only try the lock, and change nothing when it is busy:
the pending indication, the packet pool and the queue stay as they were, so the
next poll retries. A transmit takes the lock, submits, and gives it back before
it waits. The compiler checks that a queue is touched under the lock; that the
try comes first, and that nothing is lost on the busy path, is this policy. The
three bodies are closed: a changed one is a new review.

The queues' memory and addresses are the compiler's since GitHub issue #2550
(kernel/drivers/virtio_queue.tkb).
"""
import sys
from pathlib import Path

from check_io_handle_boot_phase import TOKEN, scan
from pass_line import report_pass
from source_scan import code_skeleton, per_file

ROOT = Path(__file__).resolve().parent.parent
NET_DRIVER = 'kernel/drivers/net/virtio_net.tkb'
NET_RX_BODY = """{
    let guard = match block_device_try_take() {
        BlockDeviceTry::Busy => { return NetRxAcquire::None(ready); }
        BlockDeviceTry::Taken(taken) => { taken }
    };
    let result = virtio_net_rx_acquire_locked(guard, ready);
    block_device_give(guard);
    return result;
}"""
NET_REFILL_BODY = """{
    let guard = match block_device_try_take() {
        BlockDeviceTry::Busy => { return; }
        BlockDeviceTry::Taken(taken) => { taken }
    };
    virtio_net_rx_refill_locked(guard, r);
    block_device_give(guard);
}"""
NET_TX_BODY = """{
    let guard = block_device_take_unaccounted();
    let VirtioQueueTake::Live(taken) = virtio_queue_take(guard, VIRTIO_USED_NET_TX) else {
        VirtioQueueTake::NotLive => { block_device_give(guard); return; }
    };
    let mut desc: VirtqDesc = { address, length as u32, 0, 0 };
    let mut head: VirtqHead = virtio_queue_describe(taken, 0, desc);
    atomic_word_fetch_add(&virtio_net_tx_submissions, 1);
    virtio_notify(virtio_queue_submit(guard, virtio_queue_offer(taken, head)));
    block_device_give(guard);
}"""
NET_WRAPPERS = {'net_rx_acquire': NET_RX_BODY,
                'virtio_net_rx_refill': NET_REFILL_BODY,
                'virtio_net_tx_ring': NET_TX_BODY}


@per_file
def words(text):
    return tuple(m.group() for m in TOKEN.finditer(code_skeleton(text)))


def problems_in(text):
    tokens, functions, *_ = scan(text)
    ws = tuple(t[0] for t in tokens)
    errors = []
    counts = dict.fromkeys(NET_WRAPPERS, 0)
    for first, last, _, parameters, _ in functions:
        name = ws[parameters - 1] if parameters else None
        if name not in NET_WRAPPERS:
            continue
        counts[name] += 1
        if ws[first:last + 1] != words(NET_WRAPPERS[name]):
            line = text.count('\n', 0, tokens[parameters][1]) + 1
            errors.append(f'{NET_DRIVER}:{line}: {name} must try before mutation and '
                          'release before waits/return')
    errors += [f'the net driver needs exactly one reviewed {name}, found {count}'
               for name, count in counts.items() if count != 1]
    return errors


def main():
    errors = problems_in((ROOT / NET_DRIVER).read_text())
    for error in errors:
        print('ERROR virtio-net-queue-lock: ' + error)
    if errors:
        return 1
    report_pass('virtio-net-queue-lock', 'RX and refill try the device lock before mutation; '
                'TX releases it before it waits', wrappers=len(NET_WRAPPERS))
    return 0


if __name__ == '__main__':
    sys.exit(main())
