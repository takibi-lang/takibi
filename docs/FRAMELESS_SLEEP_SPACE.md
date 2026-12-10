# #1586 frame-free TaskMutex sleep: space review

Stages 0-4 (branch issue-1586), measured 2026-12-10 with scripts/space_delta.py against origin/main b5b2dfffc, standard linked production kernels.

```
| | qemu base | qemu change | rpi5 base | rpi5 change |
| text | 927040 | 928476 | 4322224 | 4323644 |
| data | 4712 | 4728 | 5688 | 5704 |
| bss | 1368064 | 1368064 | 1867776 | 1867776 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7f0000 | 0x7f0000 |
data/BSS symbols changed:
  qemu: slot_pool_sleepers None -> 40
  qemu: task_mutex_no_task_spins None -> 8
  rpi5: slot_pool_sleepers None -> 40
  rpi5: task_mutex_no_task_spins None -> 8
no read-only data symbol changed size
```

Text +1436 (QEMU) / +1420 (RPi5) bytes: the frame-free sleep, the drain sleep and the five slot pools' sleeping acquire. Data grows 16 bytes; the two new zero-initialized globals, the no-task spin counter (8 bytes) and the five pool sleeper words (40), fit existing BSS alignment slack, so BSS and usable RAM are unchanged. No per-task memory: the sleep saves 176 bytes on the sleeper's own existing stack. Accepted.
