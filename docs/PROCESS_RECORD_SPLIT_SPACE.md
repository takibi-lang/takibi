# Space and time review: ProcessRecord, signal and exec parts (2026-12-23)

The signal, exec and identity fields of `ProcessRecord` move into parts that
are private to `process_signal_state.tkb` and `process_exec_state.tkb`, and a
new process gets its pid, session, signal state and links in one hold of the
run lock. Base: `a71b9319f`.

`python3 scripts/space_delta.py`:

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | ---: | ---: | ---: | ---: |
| text, production | 711860 | 713612 | 4157008 | 4158704 |
| text, test root | 957180 | 960820 | 4403068 | 4406740 |
| data, production | 3152 | 3152 | 4232 | 4232 |
| bss, production | 1343488 | 1343488 | 1748992 | 1748992 |

No data, BSS or read-only symbol changes its size, and the start of usable
RAM does not move. `ProcessRecord` grows from 2736 to 2760 bytes. A pool chunk
is four pages and holds five records before and after, so the number of
processes per chunk is unchanged.

RPi5, four cores at 2.4 GHz, production kernels, `scripts/run_kernel_load.py`
with 10 s per stressor and 200 hackbench loops, three runs of each kernel in
turn:

| | base | change | medians |
| --- | --- | --- | ---: |
| stress-ng fork, ops/s | 171.69, 171.99, 171.66 | 171.52, 171.66, 171.82 | -0.02% |
| stress-ng pipe, ops/s | 19264, 19413, 19215 | 19260, 19161, 19377 | -0.02% |
| hackbench, s | 16.17, 16.51, 16.66 | 16.24, 16.30, 16.68 | -1.3% |

Holds of the run lock that publish a child, measured with temporary counter
reads (54 MHz) in both kernels under the fork stressor, mean over windows of
400 forks:

| | base | change |
| --- | ---: | ---: |
| hold that assigns the pid | 5.4 us | - |
| hold that links the child | 3.0 us | - |
| one hold for both | - | 8.1 us |
| sum per fork | 8.4 us | 8.1 us |

The longest hold seen is 27 us with the change. In the base the linking hold
reached 16 us; the longest pid hold was not recorded. Most of the time is the
walk that checks that the pid is free. The hold is longer on purpose: a signal
sent during a fork must find either no child or a complete one.

## Fixed fields, handles and the backing handle's two copies (2026-12-24)

The pid, start time, kind and stack base, the handles of the fd context and
the image record, and the address-space backing's handle move into cells that
are private to `process_fixed_state.tkb`, `process_handle_state.tkb` and
`process_backing_state.tkb`. The backing's handle is kept twice, once for the
run lock and once for the process itself. Base: the change above, on main.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | ---: | ---: | ---: | ---: |
| text, production | 713612 | 714540 | 4158704 | 4159696 |
| text, test root | 960820 | 961620 | 4406740 | 4407748 |
| data, production | 3152 | 3152 | 4232 | 4232 |
| bss, production | 1343488 | 1343488 | 1748992 | 1748992 |

No data, BSS or read-only symbol changes its size, and the start of usable
RAM does not move. `ProcessRecord` grows from 2760 to 2784 bytes, 16 of them
the second copy of the handle. A chunk still holds five records.

The end of a process takes the run lock once more than before: its teardown
reads the image record's handle in a hold, where it read it without the lock.
The two releases read and clear their handle in the one hold that used to
clear it. RPi5, the same procedure as above, the two kernels in turn:

| | base | change | medians |
| --- | --- | --- | ---: |
| stress-ng fork, ops/s | 171.57, 171.52, 171.79 | 171.70, 171.36, 171.38 | -0.1% |
| stress-ng pipe, ops/s | 19441, 19605, 19593 | 19778, 19204, 19959 | +0.9% |
| hackbench, s | 16.61, 16.23, 16.50 | 16.58, 16.51, 16.45 | +0.1% |

All differences lie within the spread of the runs.

## Both steps on the kernel branches of #1768, #2138, #2106 and #2492 (2026-12-24)

Linked images, `llvm-size`, against the tree of those branches (`c9fdc41fa`):

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | ---: | ---: | ---: | ---: |
| text, production | 711468 | 714148 | 4158192 | 4160912 |
| text, test root | 956940 | 961380 | 4404444 | 4409092 |
| data, production | 3160 | 3160 | 4240 | 4240 |
| bss, production | 1343488 | 1343488 | 1748992 | 1744896 |

Production text grows by 2680 and 2720 bytes; the two steps on their own bases
add up to 2680 and 2688. No data, BSS or read-only symbol changes its size, and
the start of usable RAM does not move: on the RPi5 the longer text takes one
page of the alignment before BSS. The other branches do not touch
`ProcessRecord`, so its size and the five records of a chunk stay as measured
above. No program was timed on this tree.

## Family links and times (2026-12-27)

The family and thread links of `ProcessRecord` move into
`process_family_state.tkb` and the CPU times and ITIMER_REAL into
`process_time_state.tkb`, both under the run lock. Three answers that a
running process reads of itself with no lock become atomic cells. Base:
`04854aba0`.

`python3 scripts/space_delta.py 04854aba0`:

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | ---: | ---: | ---: | ---: |
| text, production | 748156 | 748628 | 4216608 | 4217088 |
| text, test root | 993124 | 993596 | 4462392 | 4462872 |
| data, production | 3312 | 3312 | 4352 | 4352 |
| bss, production | 18456576 | 18456576 | 19066880 | 19062784 |

No data, BSS or read-only symbol changes its size, and the start of usable RAM
does not move; on the RPi5 the longer text takes up part of the alignment gap
before BSS. `ProcessRecord` grows from 1928 to 1936 bytes, the three flags
being a word each. A pool chunk of
four pages holds eight records before and after, by the count that
`region_pool_grow` computes.

The largest frame and the deepest measured stack path are unchanged on the
three kernels (`rpi5/main.debug.o` included). Three functions of the debugger's
and reaper's paths have larger frames, `scheduled_process_diagnostic_copy_stopped`
the most, from 16 to 96 bytes in the QEMU kernel. `kernel_process_tick_charge`
keeps its size and `kernel_process_current_has_relative`, which each tick and
syscall return calls, goes from 88 to 84 bytes in the QEMU production kernel.
`kernel_process_clone_context_install` grows by 20 bytes, its parent being
read in the hold. No program was timed, and nothing ran on the RPi5.

## Waits and scheduling (2026-12-27)

The waits of `ProcessRecord` move into `process_wait_state.tkb`: eleven fields
under the run lock and the decided wait in three atomic cells. The affinity
mask, the queue links, the ready stamp and the two parked activity words move
into `process_schedule_state.tkb`, under the run lock. Base: the change above
(`6827b6ab3`).

`python3 scripts/space_delta.py 6827b6ab3`:

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | ---: | ---: | ---: | ---: |
| text, production | 748628 | 749868 | 4217088 | 4218176 |
| text, test root | 993596 | 994820 | 4462872 | 4463928 |
| data, production | 3312 | 3312 | 4352 | 4352 |
| bss, production | 18456576 | 18456576 | 19062784 | 19062784 |

No data, BSS or read-only symbol changes its size, and the start of usable RAM
does not move. `ProcessRecord` stays 1936 bytes. The deepest measured stack
path (7056 bytes on QEMU, 6960 on the RPi5) and the largest frame are
unchanged. The compiler allocates 1,018,659,034 words for the QEMU kernel,
1,015,984,632 before; the budget is 1,100,000,000.

A fork takes the run lock once more, to copy the parent's affinity mask, and
the sigwait, sigsuspend and wait4 blocks write what a waker reads in a hold.
No program was timed, and nothing ran on the RPi5.

## The last three context switch fields (2026-12-27)

`saved_sp`, `ordinary_saved_sp` and `stack_owner_cpu` move out of the body of
`ProcessRecord`: the stack owner into the schedule part under the run lock, and
the two stack pointers into one atomic word each. Base: the M2 line at
`7ad107e41`. The measurement covers the whole branch on it: the fourth slice of
the split, the lock-tied owners of #2620 and this change.

`python3 scripts/space_delta.py 7ad107e41`:

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | ---: | ---: | ---: | ---: |
| text, production | 751780 | 753076 | 4221000 | 4222144 |
| text, test root | 996764 | 998012 | 4466848 | 4467928 |
| data, production | 3312 | 3312 | 4352 | 4352 |
| bss, production | 18460672 | 18460672 | 19066880 | 19066880 |

No data, BSS or read-only symbol changes its size, and the start of usable RAM
does not move. `ProcessRecord` stays at 1936 bytes and a pool chunk of four
pages holds eight records. The test-only text falls from 170464 to 170428
bytes on QEMU and from 169268 to 169244 on RPi5, both under their ceilings. The
deepest main kernel stack paths are those of the base (7136, 7040 and 8736
bytes). The QEMU kernel compile allocates 1,014,096,486 words, 1,010,559,464 on
the base, of a budget of 1,100,000,000.

No pool, slot, header, allocation class or lifetime changes, and no hold of the
run lock is added, so no board measurement was made.
