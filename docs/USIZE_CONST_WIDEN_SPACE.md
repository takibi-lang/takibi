# Space review: wide constant operands (GitHub issue #1567)

Workload: `python3 scripts/space_delta.py origin/main` (6b83745da), both
production kernels linked in the working tree and at the base.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 950048 | 950048 | 4344472 | 4344488 |
| data | 4688 | 4688 | 5664 | 5664 |
| bss | 1351680 | 1351680 | 1830912 | 1830912 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7e8000 | 0x7e8000 |

No data or BSS symbol changed size. The only read-only change is the RPi5
`usb_provision_container` (3334781 -> 3334790 bytes): the embedded user
payload's `realtime_clock_probe` now materializes 10^18 with three
instructions instead of one wrongly wrapped 32-bit move. The QEMU kernel
is byte-identical in size. Adopted; the growth is the cost of the correct
constant.
