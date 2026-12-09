# Space review: literal operands at the sibling's type (GitHub issue #1568)

Workload: `python3 scripts/space_delta.py 56caf6cba` (#1567's head, the
branch base), both production kernels linked in the working tree and at
the base.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 950048 | 950032 | 4344488 | 4344488 |
| data | 4688 | 4688 | 5664 | 5664 |
| bss | 1351680 | 1351680 | 1830912 | 1830912 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7e8000 | 0x7e8000 |

No data or BSS symbol changed size. A u32 compared with a literal above
the i32 range (`sectors > 0xFFFFFFFF - 4` in ext2_directory_grow_logged,
and u32 checks in the user payload) now compares at 32 bits instead of
zero-extending both sides to 64 bits: the same values, two fewer
instructions. The RPi5 `usb_provision_container` grows by 3 bytes
(3334790 -> 3334793) as the compressed payload shifts; RPi5 text is
otherwise unchanged in size. Adopted.
