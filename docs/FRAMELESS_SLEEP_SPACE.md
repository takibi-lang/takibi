# #1586 frame-free TaskMutex sleep: space review

Stages 0-2 (branch issue-1586), measured 2026-12-10 with scripts/space_delta.py against origin/main c57cf5142, standard linked production kernels.

```
PASS kernel/memory-map: checked rows and 5 allocator expectations match the linked kernels
base origin/main -> working tree
| | qemu base | qemu change | rpi5 base | rpi5 change |
| text | 925824 | 926208 | 4321016 | 4321432 |
| data | 4704 | 4712 | 5680 | 5688 |
| bss | 1355776 | 1355776 | 1859584 | 1859584 |
| usable_ram_start | 0x40230000 | 0x40230000 | 0x7e8000 | 0x7e8000 |
data/BSS symbols changed:
  qemu: task_mutex_no_task_spins None -> 8
  rpi5: task_mutex_no_task_spins None -> 8
no read-only data symbol changed size
```

Text +384 (QEMU) / +416 (RPi5) bytes; data +8 (the no-task spin counter); BSS and usable RAM unchanged. No per-task memory: the sleep saves 176 bytes on the sleeper's own existing stack. Accepted.
