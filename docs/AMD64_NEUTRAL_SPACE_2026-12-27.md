# Space: the neutral steps of the AMD64 port (#2707, #2708, #2704)

2026-12-27. The kernels of this branch against its base 8a3664416, whose
kernel sources are those of 7ad107e41. Linked sizes from llvm-size, stack
depths from scripts/buildcheck_stack_depth.py. No hardware run.

| Image | text before | text after |
| --- | --- | --- |
| QEMU production | 751780 | 751744 |
| QEMU test | 996764 | 997164 |
| RPi5 production | 4221000 | 4220980 |
| RPi5 test | 4466848 | 4467216 |

Data and BSS are the same in all four, and `usable_ram_start` is unchanged.

Deepest stack path, bytes:

| Object | before | after |
| --- | --- | --- |
| QEMU main.o | 7136 | 7104 |
| RPi5 main.o | 7040 | 7008 |
| QEMU main.debug.o | 8720 | 8752 |
| RPi5 main.debug.o | 8736 | 8768 |

The release paths are shorter because a boot probe's system call is one
function, not code inlined into every probe. The debug paths grow by 32 bytes;
their margin is 464 bytes.

Per call: the dispatcher holds a 56-byte call record on its stack, and fstat
and newfstatat build a 128-byte record there and copy it out once, in place of
a zero fill and eleven stores. Instructions from the entry of
kernel_syscall_dispatch to its return, one call of each number at boot on
QEMU, before and after #2707 alone: set_tid_address 11777 and 11785, getuid
10910 and 10916, rt_sigprocmask 17055 and 17061, getpid 11764 and 11771,
and the other calls seen likewise, 0 to 9 more.

No pool, slot, header, allocation class or lifetime changes.
