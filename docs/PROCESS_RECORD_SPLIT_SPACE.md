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
run lock and once for the process itself. Base: `f29a8f597`, the change above.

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
clear it. No program was timed on the RPi5 for this step.
