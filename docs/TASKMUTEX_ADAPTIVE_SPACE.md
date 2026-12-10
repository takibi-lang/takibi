# Adaptive TaskMutex and pipe locking (#638 R2 slice 3): space review

Workload: the standard linked QEMU and RPi5 production kernels, against
origin/main d9e897ff2 (LLVM 20), measured with `python3 scripts/space_delta.py`
(2026-12-10, remeasured after the rebase onto the LLVM 20 base).
The change adds the adaptive acquire (`kernel/kernel/task_mutex_wait.tkb`),
the owner word `lockword(0, owner)`, a per-CPU owner tag array, the pipe's
dispatch-level parked route, the single-take readv/writev and the published
`poll_state` word in each pipe record.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 919520 | 925828 | 4314360 | 4321020 |
| data | 4696 | 4704 | 5672 | 5680 |
| bss | 1355776 | 1355776 | 1867776 | 1859584 |
| usable_ram_start | 0x40230000 | 0x40230000 | 0x7e8000 | 0x7e8000 |

Changed data/BSS symbols: `task_mutex_cpu_owner` (new, 32 bytes on both).
No read-only data symbol changed size. RPi5's BSS is 8192 bytes smaller
from section alignment; usable RAM starts are unchanged.

Text grows 6308 bytes (QEMU) and 6660 bytes (RPi5): the adaptive acquire,
the parked pipe route and the split pipe helpers. The pipe record grows by
one word (`poll_state`); a 3-page chunk still holds two pipes (two 4096-byte
rings plus their headers), so the pipe pool's pages per pipe are unchanged.

Assessment: accepted. The cost is code for the park path and 32 bytes of
per-CPU state; no pool, page reservation or allocator behaviour changes.
No runtime latency, stack watermark or hardware timing was measured.

Next trigger: the next change to kernel sources, layout, allocators or
compiler code generation (#1586's frame-free sleep, or the remaining
#638 R2 conversions).
