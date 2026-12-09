# SpinLock class space review (#638 R2, 2026-12-09)

Feature: the SpinLock lock class (maintainer decisions D8 = D and D22) and
the conversion of the virtio used-ring, packet and RX-handoff slots, the
RPi5 GEM ring, packet and RX-handoff slots, the xHCI ring, table and
context slots, and every generated `dma_owner_*` slot (virtio-blk receive,
xHCI mass-storage) from TaskMutex to SpinLock.

Workload and boundary: `python3 scripts/space_delta.py origin/main`
(base a303694b8), both production kernels linked and compared.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 950032 | 949784 | 4344488 | 4344480 |
| data | 4688 | 4688 | 5664 | 5664 |
| bss | 1351680 | 1351680 | 1830912 | 1830912 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7e8000 | 0x7e8000 |

No data/BSS or read-only symbol changed size. The lock word stays one
AtomicWord, so slot layouts are unchanged. QEMU text shrinks by 248 B and
RPi5 by 8 B: the virtio slots already held a caller span, which now sits
inside the guard, and the GEM, xHCI and mass-storage slots gain the
preempt count raise and lower but lose the may_block acquire path.

Assessment: adopted. No cost; the change buys a compile-time refusal of
waiting under these locks and a holder that cannot be preempted.
