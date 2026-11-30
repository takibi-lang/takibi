# Stack arrival CPU authority space review

The stack claim derives its bounded CPU number from the active
`preempt_off` scope. The ordinary arrival and the limited ext2 landing
both use this claim. Neither route adds storage or changes the
lifetime of the existing scope.

The production-source fingerprints at `3ef410a9a` and `9e30e8aa5`
are identical. The baseline ELFs were built at the former source
revision. The changed ELFs were built with the stack-claim change at
`0de02f3a2`. Counts are linked bytes from `llvm-size-19` and
`usable_ram_start` from `llvm-nm-19`.

| Platform | Text and read-only data before / after | Initialized data | BSS | Usable RAM start |
| --- | ---: | ---: | ---: | --- |
| QEMU | 906348 / 906340 | 4640 | 1310720 | 0x40220000 |
| RPi5 | 4302748 / 4302748 | 5616 | 1830912 | 0x7e0000 |

The QEMU link shrinks by eight bytes. The image reservations and both
stack layouts are unchanged. Repeat if the stack-arrival storage or
allocation workload changes.

The combined stack-claim and root-snapshot production links at
`e985f0986` use 906292 bytes of text and read-only data on QEMU
and 4302684 on RPi5, down 56 and 64 bytes from the same baseline.
Both data and BSS sizes and the usable RAM starts are unchanged.
