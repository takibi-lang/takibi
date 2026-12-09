# SpinLock class space review (#638 R2, 2026-12-09)

Feature: the SpinLock lock class (maintainer decision D8 = D) and the
conversion of the RPi5 GEM ring, packet and RX-handoff slots and the xHCI
ring, table and context slots from TaskMutex to SpinLock.

Workload and boundary: `python3 scripts/space_delta.py origin/main`
(base 6b83745da), both production kernels linked and compared.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 950048 | 950048 | 4344472 | 4344624 |
| data | 4688 | 4688 | 5664 | 5664 |
| bss | 1351680 | 1351680 | 1830912 | 1830912 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7e8000 | 0x7e8000 |

No data/BSS or read-only symbol changed size. The lock word stays one
AtomicWord, so slot layouts are unchanged. The RPi5 text grows by 152 B for
the preempt count raise and lower around each slot hold. QEMU is unchanged
because no QEMU-linked lock uses the class yet.

Assessment: adopted. The cost is code only and buys a compile-time refusal
of waiting under these locks and a holder that cannot be preempted.
