# Selected EL0 fatal-signal TCP wait space review (#1481)

Date: 2026-12-09. Change: the selected EL0 restore reserves the existing
192-byte caller-owned continuation slot before signal delivery. Its
terminating reap parks a Busy TCP connection through the reserved idle
departure. The user payload adds one fork/kill/yield scenario that
exercises the reap.

Workload: `python3 scripts/space_delta.py origin/main` (base 98c997a96).
It builds both production kernels in the working tree and at the base,
then compares the linked images.

| | qemu base | qemu change | rpi5 base | rpi5 change |
|---|---|---|---|---|
| text | 947724 | 949328 | 4341220 | 4343680 |
| data | 4688 | 4688 | 5664 | 5664 |
| bss | 1351680 | 1351680 | 1830912 | 1830912 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7e8000 | 0x7e8000 |

No data or BSS symbol changed size. On RPi5 the only read-only change is
`usb_provision_container`, which grows from 3333921 to 3334781 bytes (+860)
because it carries the larger user payload. Text grows by 1604 bytes on
QEMU and 2460 bytes on RPi5; the RPi5 figure includes that payload
growth. Usable RAM, page reservations, pools and the fixed data image are
unchanged.

The 192-byte slot lives in the selected hook's stack frame. It is the
existing reserved continuation layout, not a new allocation. The kernel
memory-map check passed on the measured build.

Assessment: the cost is code only and small for a new blocking route.
There is no cheaper representation within the approved reuse of the
existing ABI, so the change is adopted as is. Stack high-water across the
whole route, including transitive calls and IRQs, was not measured.

## Refused registration keeps the signal pending (#1481, D1)

`python3 scripts/space_delta.py HEAD~1` on the D1 change:

| | qemu base | qemu change | rpi5 base | rpi5 change |
|---|---|---|---|---|
| text | 949328 | 950048 | 4343680 | 4344472 |
| data | 4688 | 4688 | 5664 | 5664 |
| bss | 1351680 | 1351680 | 1830912 | 1830912 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7e8000 | 0x7e8000 |

Text grows by 720 bytes on QEMU and 792 bytes on RPi5. That pays for
holding the taken signal, putting it back, re-posting a consumed signal,
and the retry return. No data, BSS or read-only symbol changed size.
Assessment: the cost is code only, and it replaces a whole-kernel stop.
Adopted.
