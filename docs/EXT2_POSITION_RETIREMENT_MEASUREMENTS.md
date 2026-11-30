# ext2 position and retirement measurements

The regular ext2 paths retain an open file's position record across a
wait and serialize operations on that position. An inode may stay live
after its pathname and last FD are removed while an operation still
holds a record. A close that can park reserves a 192-byte continuation
on the calling stack before detaching the FD.

## Linked image and retained records

Normal production ELFs, with the same build targets, before and after
the ext2 position and retirement change. The baseline is `e6a383c85`
and the ext2 change is `5b0d9e355`. The last column is the later
combined verification image at `bcde7bdf9`. Sizes are bytes from
`llvm-size-19`. The reservation end is the linked `usable_ram_start`.

| Target | Metric | Baseline | ext2 change | Combined |
| --- | --- | ---: | ---: | ---: |
| QEMU | Text and read-only data | 857160 | 905256 | 904856 |
| QEMU | Initialized data | 4616 | 4648 | 4648 |
| QEMU | BSS | 1306624 | 1310720 | 1310720 |
| QEMU | Reservation end | 0x40218000 | 0x40220000 | 0x40220000 |
| RPi5 | Text and read-only data | 4252144 | 4300248 | 4299944 |
| RPi5 | Initialized data | 5592 | 5624 | 5624 |
| RPi5 | BSS | 1884160 | 1835008 | 1835008 |
| RPi5 | Reservation end | 0x7e0000 | 0x7e0000 | 0x7e0000 |

The ext2 change moves the QEMU reservation end by 32 KiB. The RPi5
reservation end stays fixed. An ELF BSS change includes layout padding
and cannot be used to infer heap savings. Compiler structure facts give
56 bytes per ext2 file-position record and 88 bytes per inode-lifetime
record. Their fixed pool headers are 24 bytes each. The inode bucket
index is 1024 bytes. The 192-byte close continuation is stack storage,
separate from those records. The standard boot pool report does not
include these two ext2 pools, so its aggregate cannot price their
resident chunks or peak occupancy.

## QEMU ext2 pool occupancy

A separate instrumented boot sampled both pools under their allocation
guards. A userspace PIE created 24 distinct files with exclusive opens,
kept all 24 FDs, unlinked the pathnames, checked that each open FD still
accepted a seek, and then closed every FD. The scratch fixture exited
zero and its disk image passed an offline read-only ext2 check.

| Phase | Position nonfree / capacity | Inode nonfree / capacity | Combined chunk bytes |
| --- | ---: | ---: | ---: |
| Before open | 0 / 0 | 0 / 0 | 0 |
| 24 independent opens | 24 / 63 | 24 / 42 | 8192 |
| All pathnames removed, FDs retained | 24 / 63 | 24 / 42 | 8192 |
| All FDs closed | 0 / 0 | 0 / 0 | 0 |

The live entries account for 1344 bytes of position records and 2112
bytes of inode records within the two chunks. The 8192 bytes include
free slots and allocator metadata. Fixed pool headers and the bucket
index remain outside that total. These are quiescent phase snapshots,
with open descriptions holding the inode lifetime. They do not measure
a concurrent operation that outlives its last FD or peak occupancy
between snapshots.

## RPi5 position acquisition

An instrumented build of `bcde7bdf9` timed the actual position acquisition
from entry into `syscall_ext2_position_take` through successful acquisition,
before clearing the keyed wait registration. The counters ran at 54 MHz.
The scratch executable first ran 4096 `lseek(fd, 0, SEEK_SET)` calls on
one pinned core. A second run forked and pinned one worker per core.
Both workers inherited the same open file and each ran 4096 calls.
The workload checked every return and the parent checked the child's
exit status. The last complete sample batches were:

| Workload and result | Samples | Timer ticks | Mean |
| --- | ---: | ---: | ---: |
| Single core, first attempt | 4096 | 62716 | 284 ns |
| Shared file on two cores, first attempt | 7168 | 245724 | 635 ns |
| Shared file on two cores, after Busy | 10 | 3499 | 6.48 us |

The two-core rows subtract the last one-core snapshot. Periodic reporting
leaves the final partial batch out. Busy samples include the keyed
wait/retry path. The test does not distinguish whether each park call
switched context. Counters and UART reporting after guard release can
perturb the workload. This is a sample of acquisition latency with one
file, with too few Busy events to estimate a tail. It does not compare
throughput to the old path or measure the full read, write or seek.

## RPi5 scheduler departure and return

A separate instrumented boot counted keyed-write waits only after the
assembly departure to idle returned and the saved frame and task were
validated. The normal two-core loop recorded 11 successful Busy-path
acquisitions and no departures in its complete reported batches. This
distinguishes a retry from a successful block.

In a controlled run, one worker entered a tagged SEEK_SET that held
the inherited open file's actual position guard for 50 ms. The other
worker delayed 1 ms, then ran the usual seek loop on the same open
description on a second CPU. The last complete batch reported eight
Busy-path acquisitions and two validated idle returns, compared with
zero idle returns in the one-core phase. Both workers completed the
checks, including the tagged seek's return value and child exit status.
These counts show scheduler departure and resume with cross-core
release. The imposed hold time is excluded from routine latency
estimates.

The combined normal image also passed all 76 QEMU views and the standard
RPi5 lane. Revisit resident chunk occupancy when a workload holds operations
across the last FD close or spans multiple chunks in each pool.

## Guarded reader cancellation

A QEMU fixture made a CPU 1 reader enter SEEK_END while holding the
position guard and made a CPU 2 mkdirat acquire the filesystem mutation
guard. The fixture held the mutation guard for eight seconds and logged
actual Blocked publication before the shell sent SIGKILL. In the fixed
image, the reader reported cancellation and wait returned status 137
before the mutation hold ended. Removing only the guarded entry's call
that arms the reader wait reproduced the defect: the reader reported
no cancellation and wait returned status 137 only after the hold ended.
The writer exited zero and the ext2 image passed a read-only filesystem
check in both runs. The hold creates the ordering; its duration is
excluded from performance measurements.

Initial reader admission already armed the fatal-signal flag, but
closed it before the syscall entered the separate guarded admission
path. Without rearming, signal delivery left a blocked guarded reader
on the wait queue. Ordinary integration runs and the keyed-position
model missed this later path. The guarded waiter now verifies its
task identity, opens the same fatal-signal scope before it can publish
Blocked, and closes that scope when the park returns. The
Ext2ReaderAdmission model covers the missing arm and missing fatal
recheck as distinct negative cases. Process reuse and the actual
stack switch remain outside the model; the runtime control exercises
one real suspend and return with a synthetic mutation hold.

## Integrated production links

The following measurements compare the actual maintained production images
at `514e18048` (published baseline) and `b855e7b54` (ext2 integration and
guarded reader cancellation). They use the same `llvm-size-19` convention
as the earlier table.

| Target | Metric | Baseline | Integrated |
| --- | --- | ---: | ---: |
| QEMU | Text and read-only data | 858976 | 906324 |
| QEMU | Initialized data | 4608 | 4640 |
| QEMU | BSS | 1306624 | 1310720 |
| QEMU | Reservation end | 0x40218000 | 0x40220000 |
| RPi5 | Text and read-only data | 4255552 | 4302868 |
| RPi5 | Initialized data | 5584 | 5616 |
| RPi5 | BSS | 1880064 | 1830912 |
| RPi5 | Reservation end | 0x7e0000 | 0x7e0000 |

The integrated QEMU image reserves 32 KiB more before the allocator.
The RPi5 reservation is unchanged. The BSS change includes linker padding.
Both compiler layouts show 192 bytes in each reserved close continuation
and 88 bytes per inode lifetime record. The pool occupancy, acquisition
timing and scheduler observations above are from their named earlier
instrumented builds.

## Integrated RPi5 acquisition sample

An isolated instrumented build of `b855e7b54` ran the existing
`position1481` workload against the RPi5 test ext2 fixture. The single-core
phase and two-core phase both finished, and the shell confirmed cleanup.
At 54 MHz, the complete batches reported:

| Phase and acquisition path | Samples | Total ticks | Mean |
| --- | ---: | ---: | ---: |
| One core, first attempt | 4096 | 63591 | 287.5 ns |
| Two cores, first attempt | 7168 | 213800 | 552.4 ns |
| Two cores, Busy observed | 14 | 6391 | 8.454 us |

The two-core phase shared one inherited open description. Of the reported
Busy acquisitions, the instrumentation observed two returns after
departure to idle for a keyed write wait. The one-core phase observed
none. Counts are cumulative snapshots from the last complete reporting
batch, so the final partial batch is absent. These measurements include
retry and resume time on the Busy path. They are one instrumented sample
and do not estimate an uninstrumented latency distribution or throughput.

## Namespace scratch release

After moving scratch release ahead of inode retirement, the maintained
links at `6d0c7c723` report 905948 bytes of text and read-only data on
QEMU and 4302588 on RPi5. Compared with `b855e7b54`, those are decreases
of 376 and 280 bytes, respectively. The data sizes, BSS sizes and usable
RAM boundaries in the integrated table are unchanged. The acquisition
sample above was taken before this namespace-only change.

## Same-CPU waiter and preempted holder

An instrumented build of `59dc935ba` ran the same inherited
open-description workload on QEMU and RPi5. Both workers were pinned
to CPU 1. The parent opened the existing test-only EL1 preemption window
for itself and extended one tagged seek inside the real position guard.
Both platforms recorded, in order, the holder entering the guard, the
waiter publishing Blocked, the holder returning while still holding
the guard, and the waiter returning from its idle departure. Every
record named CPU 1. The child then verified the parent's shared file
position, and both workers completed successfully.

The tagged hold and scoped EL1 window create the required ordering.
This run demonstrates the same-CPU scheduler path with the actual ext2
guard and ordinary continuation. It does not measure a natural
contention rate or general EL1 preemption. The RPi5 terminal harness
initially used an unavailable shell command for poweroff after the
workload and fixture cleanup had succeeded. The standard BusyBox
driver then parked all cores without rebooting or rerunning the
workload.

## Atomic first try for the position mutex

Measured the production links at `140bb839b` against `9e30e8aa5`
(the baseline ELFs at `3ef410a9a` have the same production-source
fingerprint). A successful first try skips wait registration and its
clear. A busy try retains the position and follows the registered
retry before it can publish Blocked.

| Platform | Text and read-only data before / after | Initialized data | BSS | Usable RAM start |
| --- | ---: | ---: | ---: | --- |
| QEMU | 906348 / 906380 | 4640 | 1310720 | 0x40220000 |
| RPi5 | 4302748 / 4302780 | 5616 | 1830912 | 0x7e0000 |

The linked cost is 32 bytes on each target. The change adds no stack
or pool reservation. These are size measurements. The acquisition
timings above predate the first-try change.

### Matched RPi5 acquisition measurement

Two instrumented shell images used the same ext2 image and workload
on the same RPi5. The baseline was `9e30e8aa5` and the first-try
image was `12427ceca`. Both measured from entry to successful
acquisition, through registration clear when present. The sample
ended before the recording counters and before unlock/wake. There
was no artificial hold.

| Image | Uncontended requests | Counter ticks at 54 MHz | Mean |
| --- | ---: | ---: | ---: |
| Register first | 3072 | 85370 | 514.6 ns |
| Try first | 3072 | 8593 | 51.8 ns |

Each figure is the difference between the 1024th and 4096th
successful acquisitions in the pinned single-core phase. The
single-core and shared-position two-core workloads both completed
successfully on each image, and both boots parked every core.
The 462.8 ns reduction is for the instrumented acquisition interval
in this pair. It does not quantify system-call throughput or
contended latency. The earlier timing sample stopped before
registration clear and uses a different interval.

The combined production links at `a8acf9bfd` include single root
snapshots and the stack-arrival CPU authority. Compared with
`9e30e8aa5`, text and read-only data are 24 bytes smaller on
QEMU and 32 bytes smaller on RPi5. The data, BSS, and usable RAM
figures remain as in the earlier table.

### Boot fixture for same-core position contention

The protocol-trace executable uses a shared ext2 descriptor on CPU 1.
Its holder keeps the position guard until the named child publishes
Blocked on the same CPU. The trace view requires the holder entry,
waiter publication, holder resume, and waiter resume in that order.
The waiter also observes the changed shared offset before exiting.
Both the QEMU main check and the RPi5 integration check observed the
sequence. The RPi5 run used the standard 30000 kHz SWD loader setting.

The fixture's standard production links, compared with 42c9b73d4,
add 1360 bytes of llvm-size text on QEMU and 432 bytes on RPi5.
Initialized data grows by 16 bytes on each target for fixture state.
BSS and usable RAM starts remain unchanged. The file-position record
and its allocation workload are unchanged.
