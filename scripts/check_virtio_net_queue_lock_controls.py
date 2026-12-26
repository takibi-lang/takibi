#!/usr/bin/env python3
"""Faithful controls for the net driver's three closed ways under the device lock."""
import sys

import check_virtio_net_queue_lock as policy
from control_patch import replace_once
from pass_line import CaseCount, report_pass

CASES = CaseCount()
RX = ('fn net_rx_acquire(ready: sink NetRxCanAcquire[net]) -> NetRxAcquire[net] ' +
      policy.NET_RX_BODY)
BASE = (RX +
        '\nprivate fn virtio_net_rx_refill(r: borrow mut NetRxCanAcquire[net]) ' +
        policy.NET_REFILL_BODY +
        '\nfn virtio_net_tx_ring(address: VirtioDmaAddress, length: usize) ' +
        policy.NET_TX_BODY)
TRY = '    let guard = match block_device_try_take()'
BUSY = 'return NetRxAcquire::None(ready);'


def main():
    failures = []

    def case(label, text, accept):
        CASES.note()
        errors = policy.problems_in(text)
        if bool(errors) == accept:
            failures.append(f'{label}: {errors!r}')

    case('real net driver', (policy.ROOT / policy.NET_DRIVER).read_text(), True)
    case('closed bodies', BASE, True)
    case('relayout', BASE.replace('(', '\n(\n').replace(';', '; /* layout */\n'), True)
    case('missing wrapper', replace_once(BASE, 'fn net_rx_acquire(', 'fn other_acquire('), False)
    case('second wrapper', BASE + '\nfn virtio_net_rx_refill(r: borrow mut R) ' +
         policy.NET_REFILL_BODY, False)
    for label, old, new in (
            ('blocking RX', 'match block_device_try_take()', 'match blocking_try()'),
            ('clear before try', TRY, '    atomic_word_store(&virtio_rx_irq_flag, 0);\n' + TRY),
            ('refill before try', TRY, '    virtio_net_rx_refill(ready);\n' + TRY)):
        case(label, replace_once(RX, old, new) + BASE[len(RX):], False)
    for label, old, new in (
            ('Busy flag loss', BUSY, 'atomic_word_store(&virtio_rx_irq_flag, 0); ' + BUSY),
            ('Busy mutation', BUSY, 'virtio_pkt_free_index(); ' + BUSY),
            ('wait while held', '    virtio_notify(', '    net_rx_wait(); virtio_notify('),
            ('early release', '    let mut desc: VirtqDesc',
             '    block_device_give(guard); let mut desc: VirtqDesc'),
            ('lock kept when not live', '{ block_device_give(guard); return; }', '{ return; }')):
        case(label, replace_once(BASE, old, new), False)
    for failure in failures:
        print('FAIL virtio-net-queue-lock-controls: ' + failure)
    if failures:
        return 1
    report_pass('virtio-net-queue-lock-controls',
                'each changed lock order in the net driver is refused', cases=CASES.ran)
    return 0


if __name__ == '__main__':
    sys.exit(main())
