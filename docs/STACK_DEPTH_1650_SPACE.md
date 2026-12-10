# Exec chain depth (#1650): space and depth review

After #1594 the deepest static call path in every kernel image ran from the
boot test driver through kernel_syscall_subset_probe >
syscall_vectored_connected_read_probe into an exec
(kernel_process_child_exec_prepare_with > _reserved > _commit >
process_image_pair_map_ext2_in_root > process_image_pair_probe >
process_image_map_segments > ext2 > block layer).

Two frames on that path held temporaries that are dead before the deep call:

- kernel_test_driver_run (1168 B release) held the httpd image check's
  resolved images, their copies and the pair map's arguments. The check is
  now the noinline kernel_test_httpd_images_probe: 224 B.
- process_image_pair_probe (768 B) held the heap, stack and entry setup that
  runs after both images are mapped, including three by-value image records.
  That setup is now the noinline process_image_pair_finish: 592 B.

## Deepest static call path (scripts/buildcheck_stack_depth.py)

| image | before (216d6065c) | after |
|---|---|---|
| QEMU release | 9056 | 7936 |
| QEMU debug | 13568 | 12064 |
| RPi5 release | 8960 | 7824 |
| RPi5 debug | 13472 | 11952 |

Budgets are set from these.

## Tried and not kept

- `inline` on process_image_pair_probe: deeper (QEMU 9264). The compiler
  emits no lifetime markers, so an inlined callee's allocas add to the
  caller's frame instead of sharing it.
- Moving commit's post-pair install into a noinline helper: release
  unchanged, debug -32 B; not worth the code.
- One call to kernel_process_child_exec_reserved for both image kinds in
  prepare_with: deeper (+48 B).

What remains on the chain is the resolved images passed by value: every
record argument is flattened onto the stack and copied at each of
prepare_with, reserved, commit, pair_map and pair_probe. Passing them by
reference needs the language change in #1651.

## Linked image (scripts/space_delta.py 216d6065c)

| | qemu base | qemu change | rpi5 base | rpi5 change |
|---|---|---|---|---|
| text | 930148 | 930684 | 4325424 | 4325960 |
| data | 4728 | 4728 | 5704 | 5704 |
| bss | 1376256 | 1376256 | 1875968 | 1875968 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7f0000 | 0x7f0000 |

No data, BSS or read-only symbol changed size. Text grows 536 B: two new
function prologues and the arguments passed to them. Assessment: adopted;
536 B of text for about 1.1 KiB (release) and 1.5 KiB (debug) less stack on
the deepest path.
