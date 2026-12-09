# SpinLock class space review (#638 R2, 2026-12-09)

Feature: the SpinLock lock class (maintainer decision D8 = D) and the
conversion of the virtio used-ring, packet and RX-handoff slots, the RPi5
GEM ring, packet and RX-handoff slots and the xHCI ring, table and context
slots from TaskMutex to SpinLock.

Workload and boundary: `python3 scripts/space_delta.py origin/main`
(base 6b83745da), both production kernels linked and compared.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 950048 | 949952 | 4344472 | 4344560 |
| data | 4688 | 4688 | 5664 | 5664 |
| bss | 1351680 | 1351680 | 1830912 | 1830912 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7e8000 | 0x7e8000 |

No data/BSS or read-only symbol changed size. The lock word stays one
AtomicWord, so slot layouts are unchanged. RPi5 text grows by 88 B: the
GEM and xHCI slots gain the preempt count raise and lower, and the virtio
slots lose a little. QEMU text shrinks by 96 B because the virtio slots
already held a caller span, which now sits inside the guard.

Assessment: adopted. The cost is code only and buys a compile-time refusal
of waiting under these locks and a holder that cannot be preempted.
