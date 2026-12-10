# Stack depth reduction (#1571): space and depth review

Maintainer decision D25 (D) for #1571: reduce real stack depth rather than
move bytes between frames. Three changes, measured against origin/main
44823d4be with the standard production kernels (QEMU and RPi5, release
and debug):

1. The scheduler, block/wake and ring-wrap boot probes copy the crash trace
   into `process_probe_trace`, a `struct per_cpu` store, instead of a
   1536-byte array on their own frames.
2. PID 1's ELF metadata is read into an exec window slot (the existing
   per-exec pool) instead of a 1024-byte buffer on the boot stack.
3. Every `Ext2Mount` parameter except the SetOnce publisher is
   `borrow &Ext2Mount`, so a call passes one pointer instead of a
   caller-made 64-byte copy.

## Deepest static call path

Frames from LLVM `.stack_sizes`, edges from the compiler's
`callgraph.tsv` (direct calls; recursion cut; a function without a frame
record counts 0). Indirect calls and assembly are outside the measure.

| image | deepest path before | after | scheduler probe path before | after | PID 1 start path before | after |
|---|---|---|---|---|---|---|
| QEMU release | 10624 | 9728 | 7280 | 4192 | 6032 | 4496 |
| QEMU debug | 15360 | 14240 | 9664 | 6640 | 8880 | 7056 |
| RPi5 release | 10576 | 9696 | 7216 | 4128 | 6032 | 4432 |
| RPi5 debug | 15456 | 14336 | 9664 | 6640 | 8880 | 7056 |

The deepest path in every image is the boot test driver's copy-on-write
read probe running an exec through the syscall dispatcher into ext2 and
the block layer (main > kernel_test_driver_run >
kernel_test_common_probes > kernel_syscall_cow_read_probe > ... >
block_read). It remains 14.3 KiB of the 16 KiB boot stack in the debug
images.

Frames: kernel_process_scheduler_probe 3184 -> 96 B release, 3312 -> 288 B
debug (its frame-size budget entry is deleted); kernel_init_process_start
1648 -> 528 B release, 1968 -> 768 B debug; ext2_update_regular_file
2528 -> 2400 B release, 2640 -> 2512 B debug (budget lowered to 2512).

## Linked image (scripts/space_delta.py origin/main; identical against 44823d4be and, after the rebase, 4c96aea66)

| | qemu base | qemu change | rpi5 base | rpi5 change |
|---|---|---|---|---|
| text | 950032 | 920084 | 4344488 | 4315212 |
| data | 4688 | 4696 | 5664 | 5672 |
| bss | 1351680 | 1355776 | 1830912 | 1867776 |
| usable_ram_start | 0x40238000 | 0x40230000 | 0x7e8000 | 0x7e8000 |

The only data/BSS symbol that changed is `process_probe_trace`, new at
6144 B (4 CPUs x 1536 B) in both kernels. The RPi5 BSS total grows more
than that symbol through section alignment, inside the same reservation:
`usable_ram_start` is unchanged on RPi5 and falls by 32 KiB on QEMU.
Text shrinks by about 29 KiB in both kernels, the stack copies of
`Ext2Mount` that no longer exist.

Assessment: adopted. The per-CPU trace store costs 6 KiB of BSS and no
usable RAM; it removes 3 KiB from the boot probe's frame. No pool, page or
allocator behavior changes; the exec window pool gains one boot-time
holder that releases before PID 1 is published.
