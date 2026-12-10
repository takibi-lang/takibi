# Boot test driver cow-read path depth (#1594): space and depth review

After #1571 the deepest static call path in every kernel image was the boot
test driver's copy-on-write read probe running an exec through ext2
(main > kernel_test_driver_run > kernel_test_common_probes >
kernel_syscall_cow_read_probe > kernel_syscall_dispatch > ... > block_read).
`kernel_syscall_cow_read_probe` held a 1024-byte procfs render buffer on its
own frame while its read entered the dispatcher. The buffer now lives on the
noinline helper `kernel_syscall_cow_read_expected`, which returns the
rendered length and the first eight bytes, the only bytes the probe
compares; its frame is gone before the dispatcher runs.

## Deepest static call path (scripts/buildcheck_stack_depth.py)

| image | before | after |
|---|---|---|
| QEMU release | 9760 | 8928 |
| QEMU debug | 14240 (docs/LLVM20_1597_SPACE.md) | 13536 |
| RPi5 release | 9696 | 8832 |
| RPi5 debug | 14272 | 13440 |

Measured on 5fe1baeda; the budgets are set from these. After the rebase
onto 9ce10d5d5 (which grew the shared exec chain by 128 B / 32 B) the same
images measure 9056, 13568, 8960 and 13472, inside the 256 B margin.

kernel_syscall_cow_read_probe: 1216 -> under 200 B release. The deepest path
is now a different probe (kernel_syscall_subset_probe >
syscall_vectored_connected_read_probe > ... ) into the same exec chain;
the exec chain's own frames (kernel_process_child_exec_prepare_with about
1 KiB, kernel_process_child_exec_commit, process_image_pair_probe) are what
remain. Passing `DistroElfLoadPlan` by reference was tried and is refused by
the compiler: the plan carries a borrowed image slice, and taking the address
of an authority-derived value is not implemented ("indirect local region
tracking is not implemented"). Budgets are lowered to the new depths.

## Linked image (scripts/space_delta.py origin/main 5fe1baeda; re-measured on 9ce10d5d5)

| | qemu base | qemu change | rpi5 base | rpi5 change |
|---|---|---|---|---|
| text | 928088 | 928344 | 4323332 | 4323588 |
| data | 4712 | 4712 | 5688 | 5688 |
| bss | 1376256 | 1376256 | 1875968 | 1875968 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7f0000 | 0x7f0000 |

On 9ce10d5d5: text 929892 -> 930148 (QEMU), 4325168 -> 4325424 (RPi5), the
same +256 B; everything else unchanged.

No data, BSS or read-only symbol changed size. Text grows 256 B, the new
helper's prologue and the copy of the eight-byte prefix. Assessment:
adopted; 256 B of text for about 830 B less stack on the deepest path.
