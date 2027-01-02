# Space review at a completed unit

Space is reviewed as the kernel gains capabilities, rather than minimized
before its workload exists or left until the end. A completed kernel feature,
roadmap stage, or memory-layout/allocator milestone requires measurement.
Every publication that changes production sources carries a current review.
Small corrections that leave storage and allocation behavior unchanged may
reuse evidence with a reason. These are natural-boundary reviews, not hardware
runs for every commit.

## Procedure

1. State the feature and workload. Start with the maintained bounded boot's
   pool samples and the standard linked kernel. If the new feature is not
   exercised there, add an appropriate workload rather than claiming the
   unchanged endpoint represents it. Include a live phase and teardown when
   lifetimes, fork sharing, retained capacity, or caches matter.
2. Separate payload sizes, allocator metadata, occupied and free capacity,
   reserved pages, and the fixed code/data image. Record the baseline and
   candidate under the same boundary. Timing or cache tradeoffs require real
   RPi5 evidence; QEMU can validate deterministic accounting. A linked image
   comparison does not require a hardware boot.
3. Assess the result. Adopt cheap measured improvements; propose larger
   representation, ownership, retention or compiler changes before building
   them. No arbitrary minimum and no claim of OS superiority from unequal
   functionality. An unfavorable result is valid evidence, not a failed gate.
4. Preserve the report/capture, then update `docs/SPACE_CHECKPOINT.json`.
   Record the next concrete trigger: a new resource/lifetime, a changed
   allocation workload, or completion of the next feature/stage. Do not use
   a vague promise to review someday. If the same source tree is unchanged,
   documentation-only publication needs no new measurement.

Repeat Takibi/Linux/FreeBSD only if the normalized comparison boundary changes
or the decision needs fresh observations. Internal before/after changes often
need only Takibi measurements. Reuse the existing cross-OS baseline when its
scope still answers the question. No other OS measurement is required.

## Publication gate

`scripts/land.sh` invokes `scripts/space_checkpoint.py` after rebasing and
before its clean allcheck. For production changes, the checkpoint must match
all production source blob identities in that rebased Git tree. The scope is
root Makefile, compiler/CLI sources, and kernel Takibi, C, assembly and linker
sources, excluding manually built benchmark variants. Deletions count too.
The fingerprint excludes the checkpoint itself and documentation, avoiding a
self-referential commit hash. Rebasing onto a changed source tree requires
reviewing that combination and refreshing the evidence or justified reuse.

Generate the fingerprint after the implementation commits are current:

```
python3 scripts/space_checkpoint.py --head HEAD --digest
```

For a `measured` decision on linked kernels, `python3 scripts/space_delta.py
[BASE]` builds both production kernels in the working tree and at BASE
(default `origin/main`, in a temporary worktree) and prints the llvm-size
table, separate data/BSS and read-only symbol size changes, and `usable_ram_start`,
which shows whether the image span and the page reservations moved. That
table reads `kernel.elf`, the test root's image; a second table reads
`kernel-production.elf`, the production root's image, and says whether its
loaded bytes are identical to BASE's (#1694). Quote that line when a review
claims production is unchanged: equal sizes can still hide a reordered GOT.

The checkpoint has exactly these fields:

- `date`: measurement/review date in YYYY-MM-DD form.
- `event`: `milestone` or `incremental`.
- `decision`: `measured` or `reuse`; a milestone must use `measured`.
- `source_sha256`: the fingerprint printed above.
- `workload`: the actual workload and accounting boundary.
- `evidence`: tracked nonempty report/capture paths.
- `assessment`: result and adoption decision, including unfavorable costs.
- `next_trigger`: when the next measurement becomes necessary.

Commit the checkpoint and evidence before running land. The gate refuses a
missing, stale or malformed record, absent evidence, and milestone reuse.
It cannot prove that a human chose a representative workload or honestly
classified a milestone. Maintained guidance requires that assessment; report
validators and executable tests check their narrower numeric claims. The
mechanism ensures the decision is visible and tied to the code, not that a
measurement always improves memory use.

## Private fields as a claim on bytes (2027-01-02)

Reused evidence, no new measurement, against `dda1f5a46` (#2987).
`lib/byte_claim.ml` and `lib/type_inf.ml` refuse more programs; they record
nothing that `lib/llvm_gen.ml` reads, and no kernel source changes. So no
image gains code or storage. No workload was run and no image was compared.

## AMD64 preempt word leaves and the stop under nmi (2026-12-28)

Reused evidence, no new measurement, against the record of the joined AMD64
line (`32aae09ba`). No kernel image links the new `cpu_stop.S`, `cpu.tkb` or
`cpu_stop_extern.tkb`, only `test/amd64_entry_image`, and the Makefile change
is that image's. The `nmi` mask rule is a check of effects, with
`lib/llvm_gen.ml` unchanged. So no image of the kernel gains code or storage.
When a kernel links them: the leaves are 58 bytes of text, and the CPU block
keeps its 64 bytes with a third word in its padding.
## AMD64 typed page table layer (2026-12-30)

Against `478d45424` (#2803, #2828): neither arm64 kernel compiles a changed
file, and the AMD64 boot object compiles one, `mm/page_table.tkb`, where one
comment line changes in place (read from each `main.o` dependency list). The
new layer, its `mmu_` operations and `mm/tlb.S` are linked only into the
stand-alone entry image under `test/`, so no kernel's text, data, BSS or
usable RAM can move. No workload was run and no image was measured.

## AMD64 ring 0 GS base entry review (2026-12-28)

Against `d3b17f457`: both arm64 `kernel-production.elf` images are byte for
byte the same, and `kernel.elf` text, data, BSS and usable RAM do not move
(`scripts/space_delta.py`). On AMD64 each trap `exception_entry` gains a second
entry body of 382 bytes for seven vectors. The boot image's text reaches one
more page (36,864 to 40,960 bytes) and its image span grows by the same 4,096
bytes; BSS does not grow, since the debug and machine check stacks are halves
of the existing NMI and double fault stacks. The boot image still fails its
frame ceiling and stack depth row, with the figures of the base. No workload
was run.

## Combined settings-wake and reader-drop review

Against the published `f8827dd32` normal links, the settings-wake record
grows from 80 to 88 bytes, and linked text grows by 1,136 bytes on QEMU
and RPi5. Each scheduler frame remains 144 bytes. Initialized data, BSS,
usable RAM and the RP1 DMA arena stay unchanged. Both raw ext2 images and
both packed images are byte-identical to the published baseline. Both
normal links pass the ext2 reader-drop instruction check. This is a
linked build and fixture comparison; it records no running stack
watermark or hardware timing.

## Combined settings-wake, reader-drop and exec argv review

Against the published f8827dd32 normal links, text grows by 1192 bytes
on QEMU and 1304 bytes on RPi5. The settings-wake word adds 8 bytes to
its enclosing record. Total initialized data and BSS, usable RAM starts,
and the RP1 DMA arena are unchanged. The static scheduler and exec
staging frames remain 144 and 128 bytes respectively. The prior 64-byte
pathname reader becomes a 32-byte pathname wrapper calling the 48-byte
shared byte reader. Both normal links pass the reader-drop instruction
check and the model-function map.

The new nested-exec binary matches the separately compared argv
fixture. Against f8827dd32 the normal and shell raw ext2 images have
the same lengths and occupancy, with 199 and 187 free blocks. The
packed images grow from 3333813 to 3333921 bytes, and all four fixture
digests change. The combined measurements use the current linked
artifacts and leave runtime latency and stack watermarks unmeasured.

## Combined backing publication review

Against the pending f79e87ef normal links, the backing publication change
adds 1272 bytes of QEMU text and 1240 bytes of RPi5 text. RPi5's linked BSS
start moves from 0x625000 to 0x627000 and its end remains 0x786000, giving
an 8192-byte shorter BSS span with the same sized writable symbols.
Initialized data, QEMU BSS, the usable RAM starts and the RP1 DMA arena
are unchanged. Normal and shell raw and packed ext2 images are
byte-identical to the parent links.

The scheduler, exec staging and process creation frames remain 144, 128
and 1232 bytes respectively on both targets. The owned ensure, allocation
helper, publication and setter frames measure 304, 32, 176 and 64 bytes,
as in the isolated backing-publication measurement. Allocation returns
before publication. Backing retirement uses 64 bytes and a 16-byte helper.
These are single-function frame records. Both linked stack-cache and
ext2 reader-drop checks pass in each target, along with the compiled model
map.

The cumulative text change against published f8827dd32 is +2464 bytes on
QEMU and +2544 bytes on RPi5. The settings wake record still grows by
8 bytes and the ext2 fixture changes match the preceding exec argv
review. There is no measured runtime or hardware cost in these numbers.

## AMD64 port neutral steps review (2026-12-27)

#2692, #2693, #2694, #2695 and #2702 reword how neutral code learns the boot
memory map, the boot seed, the answer to starting a CPU, the ELF machine and
the loader's name, and how drivers reach a virtio transport and name an
interrupt. `scripts/space_delta.py` of the joined tree against 26a6e3a25:
test-root text grows by 1180 bytes on QEMU (996604 to 997784) and 1200 on
RPi5 (4470312 to 4471512); production text grows by 1116 (749956 to 751072)
and 1200 (4222768 to 4223968). RPi5's initialized data grows by 8 bytes;
QEMU's data, both BSS sizes and both usable RAM starts are unchanged, and no
read-only data symbol changes size. The largest reported stack depths are
7120 (QEMU), 7024 (RPi5) and 8688 bytes (RPi5 debug link), the same as
without the boot changes. The boot memory map is a 0x270-byte record in the
frame of `<platform>_boot_memory_apply`, which returns before the scheduler
starts. No pool, slot, header or allocation class changes. The riscv32 images
were not measured, no stack watermark or timing was measured, and no board
was run.

## Symbolic link path lookup review (2026-12-29)

#2627 adds the shared ext2 path walker, symlink following, readlinkat and
the lstat/O_NOFOLLOW handling. The walker uses two 4096-byte path buffers
in each `Ext2Scratch` slot, so `ext2_scratch` grows from 8192 to 40960
bytes on both targets (+32768 bytes of static BSS). Against origin/main
at e6f841bee, the test-root linked kernels change as follows:

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 999732 | 1004472 | 4469740 | 4478056 |
| data | 4984 | 4984 | 6032 | 6032 |
| bss | 18493440 | 18526208 | 19107840 | 19132416 |
| usable_ram_start | 0x412a0000 | 0x412a8000 | 0x1880000 | 0x1888000 |

The production kernels change as follows:

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| text | 754252 | 759272 | 4223364 | 4231992 |
| data | 3320 | 3320 | 4368 | 4368 |
| bss | 18460672 | 18493440 | 19058688 | 19087360 |

`ext2_scratch` is the only data/BSS symbol that changes size (8192 to
40960 on both targets). QEMU production image bytes differ (761144 to
765512 bytes), and RPi5 production image bytes differ (4231448 to
4239312 bytes). RPi5 read-only data's `usb_provision_container` grows from
3404462 to 3407953 bytes because the fixture image gains the /lib symlinks
and the ext2-eq script changes; the QEMU test-root image similarly embeds
the fixture. Both usable RAM starts move by 0x8000 (32 KiB), which the
memory-map check accepts with its rendered allocator expectations. The
workload, pool and allocation classes are otherwise unchanged; no stack
watermark or runtime timing was measured.

## Current baseline

Address-space backing publication now takes the retained process owner in
ordinary creation and the probes that already hold one. The slot-only
probes retire the fresh backing if the process record refuses it. Normal
retirement still uses its captured backing handle.

Against bb4e23eb, the linked text total increases by 1272 bytes on QEMU
and 1240 bytes on RPi5. Initialized data and sized writable symbols are
unchanged. RPi5 reports 4096 fewer BSS bytes because its BSS start moves
from 0x625000 to 0x626000 after the text crosses a page boundary. Its BSS
end, the RP1 DMA arena, and both usable RAM starts are unchanged.
The normal and shell ext2 images and packed images are byte-identical.

The compiler reports a 1232-byte frame for process creation before and
after on both targets. Below that call, the prior fresh-publication path
has frames of 160, 352, 208 and 64 bytes for root ensure, backing ensure,
publication and record storage. The new owned route uses 304, 176 and 64
bytes for root ensure, publication and record storage. The common backing
allocation frame is 32 bytes and returns before publication. The
retirement frame grows from 48 to 64 bytes and calls a shared 16-byte
helper. These are individual frame records at the named boundaries.
Kernel stack watermarks, elapsed time and interrupt-masked time were not
measured.


Exec argument staging preserves a non-null empty argument and copies
argument bytes without applying pathname rules. Against bb4e23eb, the
normal linked text totals increase by 56 bytes on QEMU and 168 bytes on
RPi5. Initialized data, BSS, usable RAM starts and the RP1 DMA arena are
unchanged. The exec staging frame remains 128 bytes on both targets.
The old pathname reader frame was 64 bytes; the pathname wrapper now
uses 32 bytes and calls a separate 48-byte reader that exec arguments
also use. These are individual compiler frame records.

The nested-exec fixture grows from 5584 to 5696 bytes and still uses six
1 KiB filesystem blocks. The normal and shell ext2 images stay at
6291456 bytes, with 200 and 188 free blocks respectively. Each packed
image grows by 109 bytes. The raw and packed images have new digests.


The settings-wake diagnostic stores one guarded word next to the existing
fixture state. Against bb4e23eb, that symbol grows from 80 to 88 bytes on
both targets. The linked QEMU text total increases from 945260 to
946396 bytes and RPi5 from 4338948 to 4340084 bytes. Initialized data,
total BSS, the normal raw and packed ext2 images, usable RAM starts
(0x40238000 and 0x7e8000), and the RP1 DMA arena are unchanged.

The ordinary scheduler's static frame remains 144 bytes on both targets.
Its out-of-line diagnostic call has a 16-byte frame and returns after
checking the stage while unarmed. The start transition's emitted frame
remains 48 bytes. Inlining the diagnostic removed that call but increased
the scheduler frame to 160 bytes on both targets and grew linked text
further, so the out-of-line form is retained. These linked and static
measurements leave runtime latency and stack watermarks unmeasured.

The Virtio TX completion observation now receives the current used-ring
shadow from its sole reviewed caller, `virtio_net_tx_finish`. The
observation still rechecks the live used ring before returning the
completion witness. The carry-over shadow remains in the capability.

Against the normal links at 522b7d20, the QEMU TX-posted owner shrinks
from 24 to 16 bytes, including padding removed with the two-byte field.
Each packet slot shrinks from 128 to 120 bytes, for 80 fewer bytes in
the ten-slot array. The linked BSS total, initialized data and usable
RAM start (0x40238000) are unchanged. The `llvm-size` text total
shrinks by 200 bytes. The TX finish stack frame shrinks from 288 to
272 bytes and its instructions from 508 to 500 bytes. The observation
wrapper keeps its 16-byte frame and 28 bytes of instructions. The
removed setter had a 16-byte frame and 20 bytes of instructions.
The RPi5 ELF is byte-identical, with its RP1 DMA arena and usable RAM
start (0x7e8000) unchanged. This comparison measures normal linked
artifacts and compiler-reported frames. It adds no timed hardware
or allocation workload observation.

The Virtio RX completion observation receives the used-ring snapshot
index and the capability shadow from the same guarded acquire. It
compares them before issuing the existing completion witness. The
guarded descriptor-to-packet lookup and the retained RX prefix are
unchanged.

Against 7e67cd327, the QEMU RX-posted owner shrinks from 24 to 16 bytes,
including padding removed with the one-byte field. The packet slot
shrinks from 120 to 112 bytes, removing another 80 bytes from the
ten-slot array. Linked BSS and initialized data totals and the usable
RAM start (0x40238000) are unchanged. The llvm-size text total shrinks
by 296 bytes, comprising 256 bytes of .text and 40 bytes of .eh_frame.
The RX acquire frame shrinks from 512 to 464 bytes with the same set of
saved registers. Its instructions shrink from 640 to 616 bytes and the
observation wrapper keeps its 16-byte frame and 28 bytes of instructions.
The RPi5 ELF remains byte-identical, including its RP1 DMA arena and
usable RAM start (0x7e8000). No timed hardware comparison was run.

The FD layout reduction and durable RegionPool lifetime implementation have
both payload and linked-image observations, in `REGION_POOL_GENERATIONS.md`.
The QEMU endpoint sample and the existing FD/service and equal-object allocator
comparisons retain different, explicit boundaries. Production keeps one empty
FD-block/object chunk. The safety repair is accepted despite the fixed RPi5
image reservation cost; it is not a claim of reduced whole-kernel RAM.

Stopping at the first failed ext2 I/O fixture adds 416 QEMU and 384
RPi5 bytes to the linked .text section relative to 56afa42c8. The
diagnostic snapshots use local scalars and add no retained storage.
Both usable RAM starts remain 0x40228000 and 0x7e0000, respectively.
The kernel memory-map check passes on both links.

With guarded process stacks included, matched QEMU and RPi5 links add 3680
and 3704 bytes of text and read-only data against 56afa42c8. The ext2
containment change adds 416 and 384 bytes of .text and 304 bytes of .rodata
on each target relative to the guarded-stack-only links. Initialized data,
BSS, the eight shared L2 pages, and usable RAM starts are unchanged from
that stack-only comparison. The stack-only QEMU boot measured 261584
managed pages and 2047 live pages at the allocator sample, and recovered
the adjusted page baseline. The ext2 change does not alter the successful
fixture's storage operations, and it retains no new runtime data.

Printing the existing virtio timeout snapshot on the failed ext2 path adds
360 QEMU and 376 RPi5 bytes of text and read-only data against the joint
guarded-stack and ext2 containment links. Initialized data, BSS and usable
RAM starts do not change on either target. The failure diagnostic reuses
driver-owned snapshot words and leaves the successful workload unchanged.

The shared open-file status word uses byte offset 4 in the existing
`SharedObject` padding. The QEMU and RPi5 compiler layout tables both keep
the record at 112 bytes, with every other field at its previous offset.
Against fc0213760, standard links show 704 additional QEMU text bytes and
2,528 fewer RPi5 text bytes. The RPi5 total includes the changed compressed
EL0 fixture, so the whole-image difference does not measure the cost of
the syscall alone. Data, BSS, all data and BSS symbol sizes, and both
usable RAM starts are unchanged (QEMU 0x40228000, RPi5 0x7e0000).

Against the guarded-stack and ext2-containment links at e470be5e8,
the shared open-file status change adds 688 bytes to the QEMU
llvm-size text total and removes 2,544 bytes from the RPi5 total.
The RPi5 read-only data includes the changed compressed EL0 fixture.
The RPi5 .bss section starts 4 KiB earlier and extends to the same
stack boundary with the same data and BSS symbol sizes. Both usable
RAM starts stay at 0x40230000 and 0x7e8000. SharedObject stays at
112 bytes on both targets. This comparison measures the two normal
links and the object layout. The added ash probe changes the executed
descriptor workload, whose occupancy was not measured in this comparison.

Measuring the shared status change again on the virtio timeout snapshot
base gives the same linked deltas on both targets and the same usable
RAM starts and writable symbol sizes. The QEMU and RPi5 .text sections
themselves grow 544 and 512 bytes respectively. The RPi5 .rodata section
contains the compressed EL0 fixture and falls by 3,168 bytes.

The per-field uname initialization contract and copied-root PTE reader
caller policy were compared with the published 34752134 production links.
The QEMU text and read-only size grew from 917812 to 917828 bytes, while
RPi5 stayed at 4309564 bytes. Initialized data, BSS and usable RAM starts
were unchanged on both targets (0x40230000 and 0x7e8000). The existing
scratch buffer and allocation workload are retained.

The F_GETFD descriptor query and the refined L3 branch query were compared
with the 82c68db26 production links. Text and read-only data grew from
917828 to 917876 bytes on QEMU and from 4309564 to 4309788 bytes on RPi5.
The two links retained their initialized data, BSS and usable RAM starts
(0x40230000 and 0x7e8000).

Deriving the three VM pool growth-refusal addresses from the returned
regions reduces text and read-only data by 224 bytes on QEMU and 232 bytes
on RPi5 compared with the 2bc9b0f02 production links. Initialized data, BSS
and usable RAM starts (0x40230000 and 0x7e8000) remain unchanged.

The F_SETFD flag mask and typed executable-page cache sync boundary were
measured against the 265a06601 production links. Linked text and read-only
size decreased by 20 bytes on QEMU and 2636 bytes on RPi5. The RPi5 result
includes the changed compressed fixture container. Initialized data, BSS
and usable RAM starts (0x40230000 and 0x7e8000) are the same on both targets.

The ordinary one-shot signal action readback change leaves QEMU's linked
text and read-only size at 917632 bytes and adds 272 bytes on RPi5, where
the link embeds the updated fixture, relative to ce3ae7889. Initialized
data, BSS and usable RAM starts are unchanged on both targets.

Guarded stack L3 publication and descriptor duplication limit checks add
16 bytes of QEMU .text and 336 bytes of RPi5 .rodata against 83900c721.
The RPi5 link includes the updated compressed fixture. Initialized data
and BSS stay unchanged on each target, and the usable RAM starts remain
0x40230000 for QEMU and 0x7e8000 for RPi5.

Private mmap admission, reviewed image teardown callers and duplicate
descriptor result coverage leave QEMU section sizes unchanged against
e0d6fc3a2. RPi5 .rodata decreases by 2352 bytes with the updated compressed
fixture. RPi5 .bss begins one page earlier and ends at the same address.
Initialized data sizes are unchanged and usable RAM starts remain
0x40230000 for QEMU and 0x7e8000 for RPi5.

Deriving the refused TCP connection pool chunk address from the returned
region reduces linked executable text by 64 bytes on both targets
relative to `cb7ecba18`. Unwind information shrinks by 8 bytes on QEMU
and 16 bytes on RPi5. Read-only payload, writable storage and usable RAM
starts are unchanged. Each normal one-page chunk still admits 20
192-byte records under the current pool layout.

TCP connection pool rollback and ext2 regular pathname stat together add
376 QEMU and 496 RPi5 bytes of linked text and read-only data against
cb7ecba18. RPi5 embeds the updated fixture. Initialized data and BSS sizes
stay unchanged, and usable RAM starts remain 0x40230000 and 0x7e8000.

Deriving refused TCP frame and retransmit pool chunk addresses from their
returned regions reduces executable text by 112 bytes on QEMU and 96
bytes on RPi5 relative to `61b43966e`. Unwind information shrinks by 24
bytes on both targets. Read-only and writable storage sizes and usable RAM
starts are unchanged. A two-page chunk still admits five records in either
pool.

Deriving refused contention and pool-walk fixture chunk addresses from
the returned regions reduces executable text by 80 bytes on QEMU and 64
bytes on RPi5 relative to `0a5855a88`. Unwind information shrinks by eight
bytes on both. Read-only and writable storage sizes, usable RAM starts
and both one-page fixture chunk sizes are unchanged.

### Independently backed guarded process stacks

Compare the normal production links with the released `6165c43e0` links.
The seven mapped pages can come from distinct physical extents. A cache miss
requires seven individual allocator acquisitions. An eviction requires seven
individual returns. The single-slot cache preserves its mapped backing on a
hit, so hits still perform neither operation.

| Linked measure (bytes) | QEMU before | QEMU after | RPi5 before | RPi5 after |
| --- | ---: | ---: | ---: | ---: |
| Executable text | 724372 | 735908 | 768952 | 780248 |
| Read-only data | 56584 | 56584 | 3388584 | 3388584 |
| Unwind information | 136844 | 137172 | 147944 | 148280 |
| Initialized data | 136 | 136 | 336 | 336 |
| BSS section | 950272 | 950272 | 1470464 | 1458176 |
| Process record | 2496 | 2728 | 2496 | 2728 |
| Spare cell | 64 | 296 | 64 | 296 |

The BSS start moves three pages later on each target. Its end moves three
pages on QEMU and stays at 0x784000 on RPi5, where the smaller section
reflects padding absorbed by the new layout. Usable RAM still begins at
0x40230000 and 0x7e8000, respectively.

Each cache entry or unreaped process still owns seven physical backing
pages and consumes one 32 KiB alias slot with a physically unbacked 4 KiB
guard. The first physical page selects the alias, which also selects its L3
table. Occupancy across L3 bands depends on the distribution of those first
pages. The 8 GiB virtual arena and 32 KiB of shared L2 storage are unchanged.

The maintained QEMU boot reached the same 24-process probe and measured
the process-record pool at one 16 KiB chunk with one live record at boot
in both builds. Capacity per chunk falls from six records to five.
After churn, the old pool retained four chunks (65536 bytes, capacity 24,
one nonfree record) and the new pool retains five (81920 bytes, capacity
25, one nonfree record). The retained cost for this workload is 16 KiB.
The new probe also maps a stack whose backing includes two pages
separated by an allocated page, checks its guard and backing PTEs, then
returns all pages to its starting live-page count. This run measures occupancy and exercises mapping and release. Hardware
allocator lock latency remains unmeasured.

Checking that F_DUPFD skips an occupied minimum leaves both normal
kernel links' section sizes and addresses unchanged relative to
`3cc00c7fb`. Writable symbol sizes and usable RAM starts are unchanged.
The cloexec fixture uses the existing three duplicates.

The pin-sharing fixture derives its one-page chunk base from the byte
region before passing it to the pool. Relative to `a8337bf8e`, executable
text decreases by 32 bytes on QEMU and 64 bytes on RPi5. The fixture's
1632-byte local frame, read-only data, unwind information, writable
storage and usable RAM starts are unchanged. The fixture still uses one
4096-byte pool chunk and the same slot layout.

Checking oversized getpeername capacity and both sides of the length
word adds 96 bytes of EL0 executable text and 48 bytes to the probe's
stack frame relative to `a8337bf8e`. The QEMU kernel link has identical
section sizes. RPi5 embeds the updated compressed fixture and adds 144
read-only bytes. Writable storage sizes, BSS placement and usable RAM
starts are unchanged on both targets.

Checking the bytes beside the eight-byte affinity mask adds 160 bytes
of EL0 executable text and 16 bytes to the initial payload's stack frame
relative to `e21629d02`. The QEMU kernel link has identical section sizes.
The updated compressed fixture adds 80 read-only bytes on RPi5. Writable
storage sizes, BSS placement and usable RAM starts are unchanged.

Checking the words beside the two getcpu outputs adds 64 bytes of EL0
executable text and 16 bytes to the initial payload's stack frame relative
to `b72c2864f`. The QEMU kernel link has identical section sizes. The
updated compressed fixture adds 48 read-only bytes on RPi5. Writable
storage sizes, BSS placement and usable RAM starts are unchanged.

Checking the bytes beside the timer result adds 128 bytes of EL0
executable text and 32 bytes to the timer probe's stack frame relative
to `58a5b719a`. The QEMU kernel link has identical section sizes. The
updated compressed fixture adds 64 read-only bytes on RPi5. Writable
storage sizes, BSS placement and usable RAM starts are unchanged.

Checking the bytes beside the window-size reply adds 144 bytes of EL0
executable text and 16 bytes to the terminal probe's stack frame relative
to `58a5b719a`. QEMU linked sections are unchanged. RPi5 embeds the
updated compressed fixture and adds 1,056 read-only bytes. Alignment
moves the RPi5 BSS start one page up and reduces its span by one page.
The BSS end, writable symbol sizes, and usable RAM starts stay unchanged.

The combined timer and window-size fixtures were linked on both targets
against the unchanged normal kernels at `30dc0395f`. Each updated EL0
binary matches the corresponding isolated fixture build. QEMU kernel
section sizes are unchanged. On RPi5 the compressed fixtures add 1,104
read-only bytes together. Alignment moves the BSS start up one page
while its end, stack placement and writable symbol sizes stay fixed.

Checking the padding and the bytes beside the installed sigaltstack
query adds 384 bytes of linked EL0 executable text relative to
`eebc3c901`. The shared probe's frame is unchanged. Its Takibi-only
helper adds an 80-byte frame at that query, with the same syscall count
and mapped payload end. The QEMU kernel ELF is byte-identical and its
external test image carries the updated payload. The compressed RPi5
test image adds 256 read-only bytes. Both kernel writable storage sizes,
BSS placement and usable RAM starts are unchanged.

Checking the retained restorer in the ordinary one-shot signal fixture
adds 64 bytes of EL0 executable text relative to `9aa56d8b6`. The
fixture frame and QEMU link sections are unchanged. RPi5 embeds the
updated compressed fixture and adds 32 read-only bytes. Writable
storage sizes, BSS placement and usable RAM starts are unchanged.

Using length-bearing byte literals for the retained-log snapshot prefixes
and summaries removes two raw reads. Relative to `51347be0f`, linked
executable text grows by 48 bytes on QEMU and 64 bytes on RPi5. The
snapshot text helper frame grows from 32 to 48 bytes on both targets.
Read-only data, unwind data, writable storage, BSS and usable RAM starts
are unchanged.

Checking the old mask after an ordinary SIGCHLD unblock adds 32 bytes of
EL0 executable text relative to `37b92f41c`. The fixture frame and QEMU
link sections are unchanged. RPi5 embeds the updated compressed fixture
and adds 96 read-only bytes. Writable storage sizes, BSS placement and
usable RAM starts are unchanged.

Exercising a null input and checking the freshly written old value in
the existing one-shot timer disarm adds 32 bytes of EL0 executable text
relative to `ac78c108e`. The fixture frame and QEMU link sections are
unchanged. The compressed fixture adds 48 read-only bytes on RPi5.
Writable storage sizes, BSS placement and usable RAM starts are unchanged.

Using checked byte slices for the ordinary prlimit64 fixture leaves the
EL0 payload text size and its 7456-byte frame unchanged relative to
`0a0a8fdb7`. The QEMU kernel ELF is byte-identical. The fixed-size
external ext2 image carries the checked payload, and the compressed RPi5
fixture reduces linked read-only data by 80 bytes. The linked writable
storage sizes, BSS placement and usable RAM starts are unchanged.

Passing the indexed COW descriptor and its mapping loan to the managed
page copy leaf leaves both normal link section sizes and addresses
unchanged relative to `418b167f3`. The existing address mask moves from
the caller to the leaf. The COW wrapper and leaf retain their 128- and
32-byte frames, and both usable RAM starts are unchanged.

Checking temporary signal mask restoration adds 352 bytes of EL0
executable text and 16 bytes to the signal conformance probe's frame
relative to `1419abc17`. The QEMU kernel link sections are unchanged.
The compressed fixture adds 1,584 read-only bytes on RPi5. Writable
symbol sizes, BSS placement and usable RAM starts are unchanged.

Exercising bulk release with a mapped leaf on an unactivated root adds
224 bytes of QEMU text and 192 bytes of RPi5 text relative to
`be4d3f61e`. Read-only data grows by 48 bytes on each target. The
root-isolation probe's wrapper frame grows from 208 to 224 bytes, and
its helper and the bulk retirement routine keep their previous frames.
Writable sizes, the BSS placement and the usable RAM starts are unchanged.

Checking that procfs statfs overwrites all five block and inode counts
adds 96 bytes of EL0 payload text relative to `eb72224c9`. The statfs
fixture frame stays at 176 bytes and the normal QEMU kernel ELF is
byte-identical. RPi5 linked read-only data grows by 16 bytes. Writable
section sizes, BSS placement and usable RAM starts are unchanged.

Checking that an invalid getrusage selector preserves its supplied
output adds 96 bytes of EL0 payload text relative to `25ddd3bd3`.
The shared mapping fixture frame stays at 368 bytes, and the normal
QEMU kernel ELF is byte-identical. RPi5 linked read-only data grows
by 112 bytes. Writable section sizes, BSS placement and usable RAM
starts are unchanged.

Checking the node-only getcpu output adds 96 bytes of EL0 payload text
relative to `ea2523880`. The initial payload's 7456-byte frame is
unchanged. The normal QEMU kernel ELF is byte-identical and RPi5 linked
read-only data grows by 64 bytes. Writable section sizes, BSS placement
and usable RAM starts are unchanged.

The combined bounded USB diagnostic labels and node-only getcpu fixture
were linked against the normal `a72517b65` baseline. The QEMU kernel ELF
is byte-identical. The RPi5 link adds 160 bytes of text, 176 bytes of
read-only data and eight bytes of unwind data. The xHCI refusal frame
grows from 32 to 48 bytes. The other USB diagnostic frames stay the
same. The initial EL0 payload adds 96 bytes of text and retains its
7456-byte frame. Writable section sizes, BSS placement and usable RAM
starts remain unchanged on both targets.

Dropping the unused IRQ stack guard argument and extending the raw peer
TTY fixture were measured together against `c17b649dc`. Normal QEMU
text decreases by 16 bytes. Normal RPi5 text is unchanged and read-only
data grows by 112 bytes. The shared peer TTY executable gains 80 bytes
of text, retains its file size and grows its stack frame from 128 to
144 bytes. The raw ext2 image remains 6 MiB and its packed image grows
by 119 bytes. The IRQ guard and tick frames, both writable section
sizes, BSS placement and usable RAM starts are unchanged.

Reporting size and overlay extraction omissions in compiler facts leaves
both normal kernel ELFs byte-identical to the unmodified compiler's links.
The comparison used `ab5c10906`, whose kernel and compiler inputs match
`ce30f13de`. The sidecar is a host build artifact. The normal QEMU and
RPi5 solver input formula sets and linked firmware space are unchanged.

## Ordinary process root retirement

The paired normal links add 1344 bytes of QEMU text, 1312 bytes of RPi5
text and 540 bytes of unwind data on each target. Read-only data and
writable symbol sizes are unchanged. QEMU's BSS starts and ends one
page higher. The aligned boot stack and usable RAM start stay fixed.
RPi5 BSS boundaries, stack placement and usable RAM start stay fixed.
The linked allocator expectations remain 261584 pages on QEMU and
259096 on RPi5.

ProcessRecord stays at 2728 bytes. The two temporary retirement phases
occupy 64 and 24 bytes. On each target the selected nested retirement
frames grow from 16 + 240 bytes to 176 + 160 + 144 bytes. The common
reaper frame remains 96 bytes. The nested sum is a static call-path
measurement.

In the earlier trial (23bac88a to 23d136e3b), QEMU's whole-process
stack high-water mark rose from 8448 to 8800 bytes of 16384. RPi5
measured 8704 bytes for both runs. Both targets kept identical sampled
pool occupancy and passed end-of-workload page accounting.

The published adoption comparison (003dfa1c to e09f6346d) used the
same ext2 input in the normal workload. QEMU's observed process stack
high-water mark went from 9184 to 8768 bytes, and RPi5 stayed at 8704
bytes. Boot and bounded-end pool occupancy matched within each target.
The final live-page census stayed at 2052 on QEMU and 2037 on RPi5.
These workload-wide stack observations are separate from the static
frame sums above. The occupancy snapshots give no intervening peak.

Inlining the three empty ownership sinks in ordinary root retirement
removes 212 bytes of named text on both targets relative to the adopted
path. The linked text sections shrink by 208 bytes on QEMU and 192 bytes
on RPi5. Unwind data shrinks by 108 bytes on each target. Each of the
three direct caller frames shrinks by 32 bytes. The deepest of the
selected nested retirement frames shrinks by 32 bytes. Writable storage
sizes and usable RAM starts are unchanged. QEMU BSS moves down a page
without moving the aligned boot stack. Both debug images load identical
bytes because debug builds keep the calls.

## Dynamic exec auxiliary payload fixture

The shared HTTPd boot test temporarily allocates one 4096-byte page for
the ordinary dynamic stack builder. It reads the checked view before
returning the page and starting the existing combined image mapping.
The test adds no retained page or writable symbol storage. Its linked
text adds 704 bytes on QEMU and 736 bytes on RPi5, and read-only and
unwind data rise by 64 and 48 bytes on each. The boot test driver's
frame grows from 1120 to 1184 bytes. The isolated probe adds a 192-byte
frame and calls the unchanged 144-byte builder. Link alignment moves
the start of BSS up a page on both targets. QEMU's BSS end also moves
up a page. The aligned boot stack and usable RAM start are unchanged
on both targets.

The static payload check reuses the same scratch page after the dynamic
builder and before mapping. Both builders clear the page before use. The
test checks each builder's AT_RANDOM tag, address, and 16 payload bytes
through the page's owned view. The one-page peak for this fixture stays
4096 bytes, with no retained page. Against the dynamic-only fixture,
linked text grows by 544 bytes on QEMU and 448 on RPi5, and read-only
data grows by 112 bytes on each. Unwind and writable sizes, BSS bounds,
and the usable RAM start stay unchanged. On both targets, the driver
frame stays at 1184 bytes, the probe frame grows from 192 to 256 bytes,
and each builder frame stays at 144 bytes. The two builder frames are
used sequentially.

## Clone parent frame provenance

The clone continuation retains the scalar assembly interface and copies
the frame once outside the run lock. The checked stack lookup adds 768
QEMU and 800 RPi5 text bytes, and 56 and 64 unwind bytes, respectively.
Read-only and writable sizes, BSS bounds and usable RAM starts stay the
same. No persistent allocation or saved stack record is added.

The linked continuation frame grows from 32 to 48 bytes on both
targets. The old lookup wrappers use 16 and 48 bytes, and the new
wrapper and locked helper use 64 and 128. The direct continuation and
lookup subtotal therefore grows from 96 to 240 bytes, before deeper
calls. These static frames do not measure a boot watermark.

Earlier matched RPi5 measurements of the same guard-held mechanism
sampled the first 32 acquisitions from one boot per variant. They all
succeeded with IRQs previously unmasked. Median guarded work rose by 7.5 to 10.5 ticks
across cores at 54 MHz, including the matched counter instrumentation.
That comparison excludes lock wait, mask and restore, frame copy and
subsequent scheduling.

## Kernel page ownership transfer

The kernel transfer consumes the same PageOwner at each publication and
keeps the existing frame release. It returns no allocator index. Against
the prior normal links, text decreases by 16 bytes on QEMU and 32 bytes
on RPi5. The transfer frame decreases from 32 to 16 bytes on both. The
read-only, unwind and writable sections, BSS boundaries, and usable RAM
starts are unchanged. The handoff keeps the same allocation and release
workload.

## Terminal ppoll output extent

The existing shell probe checks the writable terminal result and canaries
around one poll record on its own stack. The probe ELF stays at 6296 bytes,
using seven data blocks in both ext2 images. Each raw image remains 6291456
bytes and each compressed package grows by 71 bytes. The probe leaf frame
grows from 32 to 64 bytes. The probe adds no allocation or syscall.

The normal QEMU kernel ELF is byte-identical. The RPi5 link embeds the
package, with 80 more read-only bytes and unchanged text and writable
symbol sizes. The BSS start moves up 4096 bytes and its reported span
decreases by the same amount. Its end and the usable RAM start stay fixed.

## L1 and L2 root initialization

The boot root and ordinary root constructors borrow both live page owners
at the initialization entry. They still record the physical addresses for
later use. The normal links inline the entry and retain a private scalar
routine with the same clear, descriptor construction and barrier order.

Relative to the prior normal links, text grows by 112 bytes on QEMU and
128 bytes on RPi5. Read-only, unwind and writable symbol sizes, BSS bounds
and usable RAM starts are unchanged. The direct frame of each constructor
grows by 16 bytes on both targets, and the scalar initializer retains its
32-byte frame. The allocation workload is unchanged. Debug links keep
the typed wrapper out of line.

## Peer signal mask query fixture

The same affinity probe checks an eight-byte old signal mask between two
sentinels. Its ELF still occupies 15776 bytes, with unchanged load spans.
The probe frame grows from 400 to 416 bytes. Both raw ext2 images keep
their original size and the fixture uses the same file blocks. The
compressed packages grow by 31 bytes each. QEMU uses the same kernel
ELF. The RPi5 linked read-only section grows by 32 bytes, with unchanged
text and writable symbol sizes, BSS bounds and usable RAM start.

## Peer signal action query fixture

The existing peer terminal query checks its 32-byte default action
between two sentinels. Relative to the signal-mask fixture revision
68156eff6, the helper frame grows from 688 to 704 bytes. The four ELFs
built from the shared fixture object each shrink from 13456 to 13408
file bytes and keep the same mapped pages and ext2 block counts.

The two 6 MiB raw ext2 images keep their size, and their compressed
packages grow from 3333107 to 3333149 bytes each. The normal QEMU
kernel ELF is byte-identical. The RPi5 link gains 32 read-only bytes
with unchanged text, unwind size, writable symbol sizes, BSS bounds
and usable RAM start.

## Owner-checked dynamic L3 installation

The architecture install entry now borrows the same initialized page
owner that the lazy allocation path already supplied. The page clear,
descriptor store, barrier, owner transfer and allocation workload keep
their original order.

Against the prior normal links, QEMU text shrinks by 32 bytes and
RPi5 text is unchanged. Unwind data shrinks by 24 and 32 bytes,
respectively. Read-only data, writable symbol sizes, BSS bounds and
usable RAM starts are unchanged. The caller frame remains 128 bytes
and the former 16-byte out-of-line install frame disappears. Both
debug links shrink by 32 text bytes. The debug caller stays at 192
bytes and the install frame is 96 bytes, replacing the former
96-byte adapter and 16-byte scalar install frames.

## Ext2 short-read destination suffix

The existing EL0 probe now verifies the untouched byte beyond an ext2
one-byte read at end of file. The syscall and allocation workload is
unchanged. Compared with the owner-checked L3 publication links, the
initial payload text grows by 32 bytes with its 7456-byte frame
unchanged. Both raw ext2 images remain 6 MiB. Each compressed package
grows from 3333149 to 3333195 bytes.

The normal QEMU kernel ELF is byte-identical. The RPi5 link adds 48
read-only bytes. Kernel text, unwind and writable section sizes, BSS
bounds and usable RAM starts are unchanged on both targets.

## TCGETS alias output and ext2 cross-directory replacement fixtures

The existing terminal probe now checks the whole 36-byte reply through
the alias. The existing ext2 base row adds two short writes and one
cross-directory file replacement, retaining the resulting file for the
snapshot. The external BusyBox writer path is the same.

Compared with the prior trust-policy revision, the terminal probe text
grows by 192 bytes and its main frame grows from 416 to 432 bytes.
Its mapped page and ext2 block counts are unchanged. The generated
ext2 operation script grows from 5655 to 6121 bytes, within the same
six 1 KiB data blocks. The raw images remain 6 MiB and their compressed
packages grow from 3333195 to 3333427 bytes each.

The normal QEMU kernel ELF is byte-identical. The RPi5 link adds 240
read-only bytes. Kernel text, unwind and writable section sizes, BSS
bounds and usable RAM starts are unchanged on both normal links.

## Region obligation logic selection

Reused the terminal alias query and ext2 base workload measurements.
The region emitter changes the logic declaration for the one linear
region obligation in each normal build and retains the original
equation. Compared with the measured combined fixture build, both
normal kernel objects and linked ELFs are byte-identical. The fixture
inputs, memory layout and allocation workload are the same.

## Ordinary ext2 directory record fixture

Compared with the normal links at `4622f8db9`, the existing initial EL0
payload uses the same 32-byte getdents64 buffer for the first ext2 record.
Its text grows by 96 bytes and the initial function frame remains 7456
bytes. The 4 KiB page coverage of each load segment is unchanged. Both
normal ext2 images contain the matching payload ELF, which grows from
60840 to 60936 bytes and retains 61 allocated filesystem blocks including
its indirect block. Both raw images remain 6291456 bytes and their
compressed packages grow from 3333427 to 3333443 bytes.

The normal QEMU kernel object and ELF are byte-identical. RPi5 kernel
read-only data grows by 16 bytes. Its executable section sizes are
unchanged. The two changes in the relocatable executable sections pass
the new compressed extent into the existing USB provisioning helpers.
Writable section sizes, BSS and stack bounds, and the usable RAM starts
are unchanged on both normal links.

## Refined user L3 branch lookup

Normal links against 23f065aeb retain the page-index precheck and
remove the redundant branch comparison in the private L3 lookup.
Linked QEMU text drops 16 bytes and RPi5 text drops 32 bytes. The lookup
and index helper frames remain 48 and 16 bytes, respectively, on both
targets. Read-only data, unwind, writable sections, BSS and the start
of usable RAM are unchanged. The lookup workload and fixture images
are unchanged.

## Nonempty ext2 directory removal comparison

Against 35529c194, the existing comparison script grows from 6121 to
6209 bytes and uses seven data blocks instead of six in each ext2 image.
Both raw images remain 6291456 bytes. Each compressed package grows
from 3333443 to 3333613 bytes.

The normal QEMU kernel object and ELF and the initial EL0 payload ELF
are byte-identical. Normal RPi5 read-only data grows by 160 bytes after
alignment. Its text, writable data, BSS and stack section sizes are
unchanged. The usable RAM start is unchanged on both targets.

## Ordinary TCP read destination suffix fixture

Against b4f8e710a, the initial EL0 payload text and ELF each grow by
96 bytes. The initial entry frame remains 7456 bytes. The payload
occupies 61 ext2 blocks including its indirect block in both images.
Both raw images remain 6291456 bytes, and each compressed package
grows from 3333613 to 3333686 bytes.

The normal QEMU kernel object and ELF are byte-identical. Normal RPi5
read-only data grows by 80 bytes after alignment. Kernel text, writable
data, BSS and stack section sizes, and the usable RAM start remain the
same on both targets.

## File-private user range base normalization

The typed read and write range constructors and the three existing probes
remain the callers of the base normalization helper. Making that helper
file-private changes its visibility in the compiler call graph on QEMU
and RPi5. Both normal kernel objects and linked ELFs, the initial EL0
payload ELF and both raw and compressed ext2 fixtures are byte-identical
to c0ece0143. The preceding workload and space evidence apply.

## Ext2 regular-parent mkdir refusal comparison

Against 34e7ba936, the existing comparison script grows from 6209 to
6313 bytes and still occupies seven data blocks in each ext2 image.
Both raw images remain 6291456 bytes. Each compressed package grows
from 3333686 to 3333717 bytes.

The normal QEMU kernel object and ELF and the initial EL0 payload ELF
are byte-identical. Normal RPi5 read-only data grows by 32 bytes after
alignment. Kernel text, writable data, BSS and stack section sizes and
the usable RAM start are unchanged on both targets.

## Scalar reads from the ppoll write range

Against 13787efdb, removing the exported range conversion reduces
normal text by 32 bytes and unwind data by 28 bytes on each target.
The 16-byte conversion frame is gone. The dispatch and checked read
frames stay at 192 and 48 bytes, respectively. Both field reads still
use the range-checked 32-bit load with one PAN window per load.
Read-only data, writable section sizes, BSS and usable RAM starts
are unchanged. The existing ppoll workload is unchanged.

## Validated user read ranges

Against 1228e2c94, the process-indexed read range shrinks from 40 to 16
bytes on both targets. The write range stays at 40 bytes. The normal
links reduce text by 1792 bytes on QEMU and 1728 bytes on RPi5, and
unwind data by 56 and 48 bytes, respectively. The checked read leaves
and ordinary range constructor keep their frame sizes. The ppoll
dispatch frame drops from 192 to 176 bytes. Two boot read probe frames
drop from 64 to 48 and from 96 to 64 bytes.

Read-only data and sized writable symbols are unchanged. The RPi5 BSS
section starts one page earlier and grows by one page at the same end
address. Both usable RAM starts and workload allocations are unchanged.

## Direct syslog staging copyout

Against 9ace8caa9, both normal links pass the same staging pointer and
chunk length from the snapshot producer to checked copyout, using the
existing equality and destination checks. QEMU text drops 16 bytes
and RPi5 text drops 32 bytes. The syslog copy frame drops from 96 to
80 bytes on both targets, and this path no longer calls the 16-byte
span adapter. The common writer stays at 48 bytes. Other loaded
section sizes, writable symbols and usable RAM starts are unchanged.
The snapshot workload and scratch storage are unchanged.

## Ext2 rename refusal after replacement

Against f39516f27, repeating the rename after the source has been removed
grows the existing comparison script from 6313 to 6574 bytes. It still
occupies seven data blocks in each 6291456-byte ext2 image. Each packed
image grows 21 bytes. The ordinary QEMU kernel ELF is byte-identical.
RPi5 read-only data grows 16 bytes after alignment. Other loaded section
sizes and both usable RAM starts are unchanged. Both memory maps pass.

## Direct uname copyout

The existing uname workload writes six 65-byte fields in the borrowed
syscall scratch slot. In matched normal links against f39516f27, the
direct copyout reduces QEMU .text by 16 bytes and RPi5 .text by 32 bytes.
The uname frame drops from 96 to 80 bytes on both targets, and this path
bypasses the 16-byte span adapter. The scratch reservation, all other
loaded section sizes and the usable RAM starts are unchanged. The
memory-map check passes for both links.

## Ext2 zero-byte read destination

The initial EL0 payload checks all five prefilled destination bytes
after the existing /mutable.txt read at EOF returns zero. Against
80004360d, the payload adds 96 text bytes, retains its 7456-byte entry
frame, and maps the same executable and writable pages. Both raw ext2
images remain 6 MiB. Each compressed package grows from 3333738 to
3333767 bytes. The normal QEMU kernel ELF is byte-identical. RPi5
.rodata grows 32 bytes, with unchanged kernel text, unwind and writable
section sizes. Both kernels retain their usable RAM starts and pass
the memory-map check.

## Ext2 mutation parent lookup

The normal EL0 payload checks that mkdirat reports ENOTDIR when a
regular file precedes the final parent component, and ENOENT when that
component is missing. The ext2 equivalence rows also check both refused
operations. The shared walker reads the same inode and directory blocks,
with no new on-disk metadata or retained storage. The native driver
produces a byte-identical backing image with or without the refusals.

Against be44a9ad6, the initial EL0 payload grows by 96 text and 64
read-only bytes. Its probe frame is still 176 bytes and the load
segments cover the same pages. Both raw ext2 images remain 6 MiB and
each compressed package grows from 3333767 to 3333924 bytes. The
normal QEMU and RPi5 links grow by 428 and 532 bytes in the
llvm-size text column, respectively. Data and BSS sizes and symbols
are unchanged. The usable RAM starts remain 0x40230000 and 0x7e8000,
respectively, and both memory-map checks pass.

## Syscall return stack guard frame

The normal syscall return now borrows its existing EL0 frame through
the stack guard. The numerical projection occurs only in the fatal
report, immediately before printing the same frame address. Compared
with be44a9ad6, the normal QEMU .text grows 16 bytes and RPi5 .text
is unchanged. The syscall return, guard check and fatal report frames
remain 32, 32 and 64 bytes on both targets. Other loaded section sizes,
writable symbol sizes, usable RAM starts and test images are unchanged.
Both linked kernels pass the memory-map check.

## Ext2 parent lookup and borrowed stack guard together

Against be44a9ad6, the combined normal links add 320 QEMU and 256
RPi5 bytes of text, 16 and 176 bytes of read-only data, and 108 and
100 bytes of unwind records. Writable sections, stack reservations,
and usable RAM starts are unchanged. The ext2 fixtures stay at 6 MiB
unpacked and gain 157 bytes each when packed. Both memory maps pass.

## Typed user leaf publication

The matched normal links against be44a9ad6 carry an erased reference
from successful retain to installation or rollback. In both links,
.text grows 288 bytes and .eh_frame grows 72 bytes. Inlining the
retained bridges removes their separate frames. The ordinary clone
walk frame grows from 544 to 560 bytes on both links. The permission
operation uses one backing snapshot and one descriptor read before
the existing break-before-make sequence.
Other loaded section sizes, writable symbol sizes and usable RAM
starts stay the same. Both links pass the memory-map check.

## Concrete guard on the page-pool accessor

The normal page allocator and boot initialization use a concrete
page-pool guard at the record accessor. Both graphs retain the same
33 callers. Representative boot and locked allocation calls stop
passing the redundant cell pointer. The accessor still returns the
linked cell base, with the value at offset 0 and the lock at 16608
in the 16624-byte cell. The compiler ties the returned reference to the
guard's lifetime. The reference conversion still depends on this layout
and the caller's exclusion.

Against be44a9ad6, the normal links reduce the llvm-size text totals
by 272 bytes on QEMU and 224 bytes on RPi5. Writable symbol sizes and
usable RAM starts stay at the previous boundaries. The initial EL0
payload and the raw and compressed ext2 images are byte-identical.
The QEMU compiler allocates 940250187 words against its 946000000-word
limit, up from 938666526 words. Cold initialization replay takes
3.85 seconds on QEMU and 4.44 seconds on RPi5 against each 5-second limit.

## Typed publication and concrete page-pool guard together

Against 6fda43a69, the combined normal links add 16 QEMU and 64
RPi5 text bytes and 72 unwind bytes on both targets. Read-only
data, writable sections and symbols, stack reservations, and usable
RAM starts are unchanged. The clone walk frame grows from 544 to
560 bytes on both targets. The EL0 payload and both pairs of raw
and packed ext2 images are byte-identical. Both memory maps and
the model correspondence check pass.

QEMU compiler allocation grows from 938906478 to 940722866 words
under the 946000000-word budget. Cold initialization replay takes
3.85 seconds on QEMU and 4.44 seconds on RPi5 under the 5-second
limits. These are whole-build observations for the combined inputs.
The source census stays at 13425 frame lines, 15 raw mint files,
and 179 unsafe blocks.

## Clone exception-frame alignment tail

The existing clone frame copy reads the 808 bytes declared by
ExceptionFrame and clears the final eight bytes of the child's slot.
The 816-byte stack slot still gives the exception entry and restore
code their required alignment. Static assertions tie the checked
destination slice to both the ABI slot size and the declared payload.

Compared with the normal links at 8fbe50ba6, frame_copy grows by 24
bytes on each platform and keeps its 16-byte frame. The llvm-size text
total grows from 932416 to 932448 bytes on QEMU and from 4324728 to
4324760 bytes on RPi5. The copy drops eight source byte loads and eight
destination byte stores, then clears the alignment tail with one zero
word store. Writable sections and symbol sizes, usable RAM starts,
generated frame offsets, the EL0 payload, and both raw and packed ext2
images are unchanged. Both memory maps pass.

## Zero-only leaf teardown with the clone frame tail

Compared with the measured clone-frame-tail build, the clear-only
entry adds 96 executable bytes on each platform and adds 32 QEMU
and 40 RPi5 unwind bytes. Against 8fbe50ba6 the two changes together
add 128 executable bytes per target. The RPi5 read-only segment and
BSS start each move up one page. The BSS section is one page
smaller, with identical sized writable symbols and an unchanged
usable RAM start. QEMU writable section sizes and usable RAM start
are unchanged. The EL0 payload and raw and packed ext2 images
are byte-identical. Both normal maps and the model correspondence
check pass.

The physical leaf teardown frame is 48 bytes on both targets,
down from 64. Its callers retain their 64-byte and 240-byte frames.
The clone frame copy retains its 16-byte frame. Teardown clears a
nonzero entry before the same ASID-dependent maintenance, and adds
no raw access sites or retained fields. The compiler records one
additional initialization certificate for the 808-byte frame
payload and none for the teardown entry. The combined QEMU compile
uses 941432723 allocation words of its 946000000 limit. Cold
initialization recheck takes 3.92 seconds on QEMU and 4.52 on RPi5.

Restricting `page_owner_new` to its allocator file leaves both
normal main objects and linked kernels byte-identical to c4ceb47ed.
The EL0 payload and the raw and packed ext2 images also match.

Requiring EL0 frame operands during clone publication leaves both
normal main objects and linked kernels byte-identical to 5a51efc81.
The EL0 payload and raw and packed ext2 images match.

Restricting the signal context readers to EL0 frame operands leaves both
normal main objects and linked kernels byte-identical to 6af648f23.
The raw and packed ext2 images also match.

Restricting the boot identity L3 fill to its MMU file leaves both normal
main objects and linked kernels byte-identical to e80a396e0. The raw and
packed ext2 images also match.

Restricting the page run owner constructor to its allocator file leaves
both normal main objects, linked kernels and the raw and packed ext2
images byte-identical to eb86329d4.

Checking the returned flags and mask in the existing one-shot signal
fixture adds 32 bytes of EL0 executable text relative to `eb86329d4`.
The probe still uses a 128-byte stack frame, and the mapped payload end
is unchanged. The QEMU kernel ELF is byte-identical. The packed ext2
fixture grows by 34 bytes, and the RPi5 link adds 32 read-only bytes.
Writable section sizes, BSS placement and usable RAM starts are unchanged.

Restricting the single-leaf TLB invalidation to the MMU file leaves both
normal main objects, linked kernels, the EL0 payload, and both ext2
fixtures byte-identical to 2a393a2be.

The scoped parent clone walk reuses the 24-byte root snapshot. Compared
with bfffc8b2d, normal text grows by 16 bytes on QEMU and is unchanged
on RPi5. The clone worker's 560-byte stack frame, caller and boot
probe frame sizes, writable sections and usable RAM starts are
unchanged. The EL0 payload and both ext2 fixtures are byte-identical.

Requiring the same process owner for ordinary reap image accounting
adds 16 text bytes on QEMU and no text on RPi5 relative to 4db620758.
The 96-byte scheduler reaper frame and 64-byte image teardown frame
are unchanged. The image handle getter now runs under the existing
teardown frame. On both targets the getter's largest returning
direct-call chain grows from 384 to 448 bytes starting at the reaper.
The unchanged image take reaches at least 576 bytes through a live
image record, so the getter does not raise the ordinary returning
peak. The existing stale-owner stop enters its fatal path with the
additional 64-byte frame. Writable sections, usable RAM starts,
the EL0 payload and the raw and packed ext2 fixtures are unchanged.

Combining the FD reap owner adapter with the live close continuation
description adds four bytes to the reaper on each target relative to
fa636af60. Total linked text, writable section sizes, and usable RAM
starts remain unchanged. The slot projection has one additional
16-byte call frame below the later teardown paths. The existing FD
teardown, image teardown, and close reservation bodies have identical
linked instructions. The EL0 payload and raw and packed ext2 fixtures
match byte for byte.

Requiring the matching process owner and Reapable reservation for
image recovery leaves both normal kernel ELFs, the EL0 payload and
both ext2 fixtures byte-identical to be498d045. Each relocatable
object emits a 108-byte copy of the inline adapter, discarded by
the final link. The object files grow by 688 bytes on QEMU and
560 bytes on RPi5, including object metadata.

Deriving reap image record release from the process owner preserves
both linked section sizes and usable RAM starts relative to 9fcfbebfc.
The moved adapter remains 92 bytes of code with a 48-byte frame. Its
slot projection adds one 16-byte call frame under the existing
adapter, below the later image release path. The reaper and raw release
frames, EL0 payload and raw and packed ext2 fixtures are unchanged.

Separating the selected EL0 stack-adoption hook adds 692 QEMU text
bytes and 676 RPi5 text bytes relative to 997e194bf, and 112 unwind
bytes on each target. The new syscall return target contributes a
32-byte call frame under the existing return tail on both links.
The selected adoption hook and its signal delivery helper each use
32 bytes. These are individual frame sizes. Read-only and writable
data sizes, BSS placement, usable RAM starts, the EL0 payload and
both raw and packed ext2 fixtures are unchanged.

Checking the canonical selected EL0 frame before scheduler commit adds
240 QEMU text bytes and 224 RPi5 text bytes relative to 05c602a5b,
and 36 unwind bytes on each target. The scheduler selection frame grows
from 128 to 144 bytes. The reservation body retains its 192-byte frame.
The selected-only headroom helper uses 48 bytes. Read-only and writable
section sizes, BSS placement, usable RAM starts, the EL0 payload and
both raw and packed ext2 fixtures are unchanged.

## Sparse user L3 table owners

Normal links against `c6dfb02bd` add 7472 QEMU and 7744 RPi5 bytes
of .text, plus 1648 and 1640 bytes of unwind data. The aggregate
llvm-size text increases are 9120 and 9384 bytes. Both data totals
increase eight bytes. The QEMU BSS total is unchanged. The RPi5 BSS
total is 8192 bytes smaller because of section placement. Its physical
end and the first usable RAM address, 0x7e8000, are unchanged. On QEMU
the BSS end moves from 0x401d0000 to 0x401d3000. The existing 32 KiB
stack alignment moves the whole stack region and the first usable RAM
address from 0x40230000 to 0x40238000. This adds eight pages to the
fixed QEMU reservation.

Both compiler layout tables report a 96-byte sparse owner record, an
eight-byte state word per allocator slot, a 24-byte pool head and a
24-byte exec reservation. One 4096-byte pool chunk fits 38 records.
The backing record grows from 40 to 56 bytes. The temporary 280-byte
retirement batch holds 16 handle pairs and the root. The normal bulk
retirement frame grows from 240 to 416 bytes on QEMU. The completion
and flush helpers use 48 and 16 bytes. These are direct frame sizes.
The first sealed by-value batch trial used a 2400-byte bulk frame and
was replaced by a scoped read-only borrow.

The bounded QEMU boot exercises 17 L3 branches on one temporary root
and one branch on a second root. It checks the live allocator count
against the measured sparse chunk delta, then requires both counts
to return to their prior values after a full batch and its tail. It
passes the existing 76 views, including root isolation, exec reserve
accounting, and final allocation cleanup. The same lane observes the
existing pre-prepare argv allocation refusal. The separate QEMU
exec-ENOMEM lane observes one Held L3 record, forces the second
reservation to refuse, and checks rollback and old-image continuation
as described in the [memory safety contract](MEMORY_SAFETY_CONTRACT.md).
It leaves natural pressure and rollback of newly grown chunks untested.
The boot fixture does not print an overall owner-pool peak.

Paired RPi5 boot measurements compare `c6dfb02bd` and `705df340a` with
identical temporary timing code in the common root-isolation fixture.
The same normal hardware lane ran before/after, after/before, then
before/after. All six runs passed 76 views, DDB and poweroff. Both linked
embedded ext2 payloads match the published ordinary baseline byte for
byte after decoding (SHA-256
`832feef65f3eeb4e0a85b1895d71d4ac8cd6edc93f2ba136f68c776a8408ccef`).
The timers run before platform network and USB provisioning, and the
fixture prints the durations after both roots have been released.
The temporary pre-adoption build used the same published 1,208,000,000
word host compiler ceiling as the later build. Its QEMU prerequisite
allocated 946,038,680 words, above the historical 946,000,000 ceiling.

The 54 MHz timer's back-to-back reads took zero or one tick. Each row
shows before-to-after ticks in the three matched pairs.

| Root-isolation interval | Pair 1 | Pair 2 | Pair 3 | Median paired increase |
| --- | ---: | ---: | ---: | ---: |
| Fresh ordinary map, A | 83 to 134 | 77 to 123 | 76 to 127 | 51 ticks (0.94 us) |
| Fresh ordinary map, B | 64 to 97 | 67 to 92 | 66 to 96 | 30 ticks (0.56 us) |
| Whole root release, B | 374 to 445 | 370 to 452 | 373 to 430 | 71 ticks (1.31 us) |
| Whole root release, A | 347 to 389 | 347 to 392 | 344 to 389 | 45 ticks (0.83 us) |

Both maps start after leaf payload initialization and include fresh
table allocation and mapping. Root B has one live read-only leaf at
release; root A's leaf was cleared explicitly. Whole-root release also
includes L1/L2 and backing release. These are elapsed intervals for
this fixture, including allocator and lock work. Both roots are
unactivated ASID-zero roots with one L3 branch. The results do not
isolate pool lock hold time, full batches, nonzero-ASID invalidation
or production exec latency.

A QEMU-only compile and link trial disabled inlining at the fresh
page map entrance. It saved 824 bytes of aggregate text at the cost
of one more call, with the same BSS end and first usable RAM address.
The measured candidate retains the boot-verified inline entrance.
Remeasure pool occupancy, lock hold times and linked reservation when
the branch index, exec reservation, or retirement batch changes.

The QEMU compile allocates 966,370,981 OCaml words against 944,297,610
at the baseline. The minimal sparse-pool overlay already allocates
956,565,361 words before connecting exec or retirement. Matched
phase counters show an additional 16,930,858 words during type
checking and 5,084,700 across parsing, lowering, policy checks and
code generation. The candidate call graph adds 104 generated region
functions and 25 address-space functions. The noinline experiment
saves only 4,462 compiler words. The compile ceiling restores the
existing approximately 25 percent headroom at 1,208,000,000 words.

The root-zero list head now lives in a separate 24-byte locked cell.
The boot-published BSS symbol restores the original 56-byte layout,
including its first 16 bytes for the secondary handoff. Compared with
the previously measured sparse-owner implementation, both normal
links add 304 bytes to the llvm-size text total and eight to the
data total. Both BSS totals and first usable RAM addresses stay
fixed. The revised QEMU compile allocates 966,633,949 words within
the existing refreshed ceiling. The previous QEMU boot exercised the
same allocation and retirement workload. The split's verification
uses the linked boot layout and both normal global-protection tables.

## Locked page-owner tag visibility

Making the kernel allocator's locked page-owner tag probe file-private
leaves both normal QEMU and RPi5 kernel ELFs and main objects byte-for-byte
identical to the public baseline. The single boot probe caller and raw
site counts are unchanged. The existing allocation workload and measured
sparse L3 occupancy still apply.

## Repeated separators in ext2 mutation parents

Compared with `75adf0335`, the normal QEMU link adds 16 bytes to
aggregate readonly size. The RPi5 aggregate readonly size falls by
112 bytes, including the effect of a packed fixture that is 174 bytes
smaller. Writable sections, BSS, first usable RAM, and the direct
stack frames of the parent adapter and shared walker are unchanged
on both targets. The raw ext2 fixtures remain 6 MiB. The EL0 payload
ELF grows by 288 bytes for the direct mkdirat errno and success checks.

## Relative ext2 mutation directory descriptors

Compared with `ac13da1db`, the linked parent adapter grows by four code
bytes per target. Its direct frame stays at 176 bytes. A relative path
with an explicit descriptor uses one call to the existing 96-byte
`unified_fd_snapshot` frame. Before the change, the 32-byte directory
adapter called the 64-byte directory lookup, then a successful path
looked up the descriptor again and read its directory inode separately.
The snapshot returns its tag and 24-byte payload in registers. The
non-directory path also checks the live object's tag and generation.
These are static call and frame observations.

The QEMU linked section sizes stay unchanged. The RPi5 aggregate
readonly size grows 80 bytes, including the packed fixture. The EL0
payload file grows 320 bytes, and each packed fixture grows 81 bytes.
The raw fixtures remain 6 MiB. Writable sections, BSS, and the first
usable RAM address stay unchanged on both targets.

## Ordinary user-leaf installation permit

Against `5d913bbd8`, the normal links increase the llvm-size text total
by 60 bytes on QEMU and 28 bytes on RPi5. Data, BSS and the usable RAM
starts (QEMU 0x40238000 and RPi5 0x7e8000) are unchanged. In the object
frame records on both targets, the ordinary map entry grows from 128
to 144 bytes, the retained map entry remains 96 bytes, and the private
writer remains 192 bytes. The old out-of-line MMU updater is now inlined
into that writer. Individual frame sizes do not describe the worst
linked call chain. The permit itself is erased. The same normal QEMU
integration passed 76 views, the ext2 postcheck and four shell PTY
checks. No operation latency is inferred from this run.

### BusyBox fixture package refresh

Replacing both Alpine BusyBox r31 packages with r32 leaves the extracted
static executable at 1,116,408 bytes and the dynamic extras executable at
132,840 bytes. Both ext2 fixtures retain their 6,291,456-byte raw size.
Each LZ4 container grows from 3,333,835 to 3,333,869 bytes. The normal
QEMU link is byte-identical. The normal RPi5 link adds 32 bytes to the
`llvm-size` text category, which includes the compressed fixture in read-only
data. Initialized data and BSS are unchanged on both targets. Usable RAM
still begins at `0x40238000` on QEMU and `0x7e8000` on RPi5, and the
linked memory-map check passes.

### musl fixture package refresh

The Alpine musl r3 loader is the same 723,480-byte size as r2. Both ext2
fixtures remain 6,291,456 bytes raw. Each LZ4 container shrinks by 43 bytes,
from 3,333,869 to 3,333,826 bytes. Updating the boot probe's expected
interpreter entry changes the QEMU ELF while preserving its section sizes.
The RPi5 link shrinks by 32 bytes in the `llvm-size` text category, which
includes the compressed fixture. Initialized data and BSS are unchanged.
Usable RAM starts remain `0x40238000` on QEMU and `0x7e8000` on RPi5.

### BusyBox r35 fixture package refresh

Alpine r33 to r35 patch ash, awk and wget. The static executable stays at
1,116,408 bytes (its text segment uses 568 bytes more of the page padding) and
the dynamic extras executable at 132,840 bytes. Both ext2 fixtures keep their
8,388,608 raw bytes and 143 free blocks. Each LZ4 container grows by 335
bytes, from 3,378,483 to 3,378,818. The linked memory-map check passes with
unchanged rows. No kernel source, storage or pool changes.

### Borrowed preemption span for clone teardown

The private clone teardown entry now borrows the existing preemption span
while it installs the permanent boot root and releases the clone mappings.
In the normal links, the existing reap helper keeps the same 196 instruction
bytes, 160-byte frame and saved-register slots on both targets. The private
inline helper has no separate linked frame. The build checks the span at
this entry without establishing CPU identity or covering other root
activation paths.

Relative to `be119531e`, linked QEMU text shrinks by 4 bytes and linked RPi5
text grows by 4 bytes. Initialized data, BSS and usable RAM starts are
unchanged. The linked memory-map check passes.

## Idle-start diagnostic claim

For both normal links, the idle-start routine retains its 96-byte frame.
The existing claim helpers add two calls on the admitted path and each
uses a 16-byte frame. Each of these calls returns before or after the
unchanged call to the reserved-start routine, whose own frame is 144
bytes. The two new immediate call paths therefore use 112 bytes each,
below the existing 240-byte immediate reserved-start path. These figures
describe the linked frames at those calls. Elapsed time and whole-stack
high-water marks were not measured.

The claim storage remains 32 bytes. Compared with 916b5f9a, linked text,
initialized data, BSS, and the first usable RAM address are unchanged on
QEMU and RPi5. The acquire and release of the existing preemption region
and run lock stay in their original order. The linear claim makes the
diagnostic clear mandatory without adding another region or mask operation.

### Static kernel stack names

Compared with the normal links at 1014e5c2, naming all twelve static stack
runs adds 484 bytes of linked text on QEMU and 492 bytes on RPi5. Initialized
data, BSS and usable RAM starts are unchanged on both targets. The linked
reporter still has a 32-byte frame. Its static classifier is inlined, and the
dynamic miss reaches the existing 560-byte fallback after classification for
an immediate combined frame of 592 bytes. The earlier combined classifier and
fallback candidate allocated its 560-byte frame even on static non-boot hits
and was discarded. The comparison covers normal linked code. The debug build
has different inlining settings. Timing and physical stack availability were
not measured.

## Signal fault comparison fixture

The shared EL0 signal conformance fixture adds PC alignment and breakpoint
cases. Against 1014e5c2, its ELF file grows from 62088 to 62392 bytes.
Executable text grows by 120 bytes and read-only data by 32 bytes.
The compiled parent probe and child selector frames stay at 176 and
16 bytes.

The normal and shell ext2 fixtures stay at 6291456 bytes each. The payload
uses the same number of blocks, and free block and inode counts stay the
same in both images. Both padded compressed containers grow by 268 bytes
from 3333826 to 3334094. The normal QEMU kernel ELF is byte-identical.
The normal RPi5 ELF gains 256 bytes of aligned read-only data. The text,
writable data and BSS lengths are unchanged on both targets. The usable
RAM starts remain 0x40238000 on QEMU and 0x7e8000 on RPi5. The RP1 DMA
arena remains 0x640000 to 0x680000. This measures linked files and ext2
occupancy, with no new allocator or timing observation.

### Combined normal links

With the stack-name and signal fixture changes linked together, the
`llvm-size` text totals rise by 484 bytes on QEMU and 748 bytes on RPi5
relative to 1014e5c2. The `.text` sections grow by 176 and 192 bytes,
and `.rodata` grows by 304 and 560 bytes, respectively. Initialized
data, BSS, usable RAM starts and the RP1 DMA arena are unchanged. Both
links contain twelve static stack labels. Static classification uses the
existing 32-byte reporter frame, and the immediate dynamic path still
uses 592 bytes. Both ext2 files remain 6291456 bytes with unchanged free
blocks and inodes. Both packed files grow by 268 bytes. The comparison
covers normal host-built artifacts. Debug frames, timing and physical
stack availability were not measured.

### Ext2 equivalence progress

Compared with the normal links at bb4e23eb, the progress-reporting fixture
uses one more KiB block in each ext2 image. Their raw lengths stay
6291456 bytes and free inode counts are unchanged. Both compressed images
shrink from 3334094 to 3333813 bytes. The QEMU kernel ELF is byte-identical.
The RPi5 read-only data section shrinks by 272 bytes. Executable text,
initialized data, BSS, usable RAM starts and the RP1 DMA arena are unchanged.
This compares image artifacts and filesystem occupancy. It does not measure
the runtime cost or establish the cause of the earlier failure.

### Agreement at sizeof code generation boundaries

The ordinary expression, evaluated static assertion, and direct usize
global checks produce byte-identical normal QEMU and RPi5 ELFs relative
to f79e87ef5. The linked text totals remain 946452 and 4339980 bytes,
respectively. Initialized data, BSS, usable RAM starts and the RP1 DMA
window are unchanged. The normal and shell ext2 fixtures match byte for
byte in both raw and packed form. This review compares build artifacts;
compiler time and memory cost were not measured.

With process backing publication and the sizeof checks stacked, both
normal ELFs match the backing-publication links at d79dc4e1 byte for
byte. Their call graph, source signature, global, struct layout and
generated switch tables also match. All four raw and packed normal and
shell ext2 images match the public f79e87ef5 baseline. The combined
linked text totals therefore grow by 1272 bytes on QEMU and 1240 bytes
on RPi5 relative to that public baseline. Writable objects and usable
RAM boundaries stay the same. The RPi5 BSS span is 8192 bytes shorter
because its start moves across two pages while its end stays fixed.

### Agreement at nested global sizeof operands

Moving the global `sizeof` check into the aggregate constant evaluator
produces byte-identical QEMU and RPi5 `main.o` objects and all 49 linked
ELFs of `make kernelbuild` (normal, shell, DMA, invariant, GEM-TX
fixtures and RPi5 user payloads) relative to the `9a13a7fc1` compiler.
Text, initialized data, BSS, usable RAM starts and the RP1 DMA window are
therefore unchanged. This compares build artifacts; compiler time and
memory cost were not measured.

The cast and negation check that follows adds no emitted code either:
with it, the same 51 artifacts again match the `9a13a7fc1` compiler's
hashes byte for byte.

The parser type-position fold check likewise leaves those 51 artifacts
byte-identical to the `9a13a7fc1` compiler's; its records live only in
the compiler.

Recording generic type-position folds after monomorphization also leaves
the 51 artifacts byte-identical to the `9a13a7fc1` compiler's.

Exporting `size-value` obligations for those folds changes only the
compiler's facts sidecar; the 51 artifacts stay byte-identical to the
`9a13a7fc1` compiler's.

Checking each `offsetof` decision at code generation (#1545) leaves
all 49 linked ELFs byte-identical to the `ca3f1cc32` compiler's.

Exporting `offset-value` obligations for `offsetof` decisions (#1546)
changes only the compiler's facts sidecar. All 60 kernel/build ELF, image
and binary artifacts stay byte-identical to the `fe0bd7fc8` compiler's.
This includes the pointer-width layouts claimed at their emitted offset.
The common-mode fault changes lowering only under the internal fault flag.

Claiming pointer-width and unpacked layouts in `size-value` and
`offset-value` (#1564) changes only the facts sidecar. All 51 kernel/build
ELF, image and binary artifacts stay byte-identical to the `e0a366b2f`
compiler's.

Claiming `align(N)`, enum and function-pointer layouts in `size-value` and
`offset-value` (#1574) changes only the facts sidecar. All 51 kernel/build
ELF, image and binary artifacts stay byte-identical to the #1564 branch
compiler's (`70c264240`). The layout faults change lowering only under the
internal fault flag.

Claiming variant (generic and `Place` instances included), `SrcLoc`, slice
and `alignof` layouts (#1580) changes
only the facts sidecar. All 51 kernel/build ELF, image and binary
artifacts stay byte-identical to the #1564 branch compiler's
(`70c264240`). The layout faults change lowering only under the internal
fault flag.

Moving AArch64 system instructions behind the arch API (#1551) leaves both
production kernels' text, data, BSS and usable_ram_start unchanged against
`6b83745da` (`scripts/space_delta.py`: QEMU text 950048, RPi5 text 4344472;
no data, BSS or read-only symbol changed size). The disassembly differs in
two renamed symbols and one instruction: `tcp_pin_cost_clock` now inlines
`mrs CNTPCT_EL0` where it called `read_cntpct`.

Resolving `use "kernel/arch/@/...";` through `--arch-dir` (#1561) moves
54 arch-neutral uses without changing the resolved closure. All 99
kernel/build objects, ELFs, images, call graphs and depfiles of the QEMU and
RPi5 release and debug builds hash identically with the uses written
through `@` and spelled out as `kernel/arch/arm64`.

Rejecting over-wide `usize`/`isize` literals and shift counts on 32-bit
targets (#1558) leaves all 51 kernel/build ELF, image and binary artifacts
byte-identical to the `e0a366b2f` compiler's: the rules are vacuous at
64 bits and the builtin region text is unchanged there.

Shifting the arch-neutral 64-bit splits and joins in `u64` (#1566) leaves
75 of 77 kernel/build ELF, image and binary artifacts byte-identical to
`f97b3a3c9`'s. The two kernel-debug.elf files differ only in DWARF line
data; their .text, .rodata and .data sections are identical.

Moving the AArch64 user descriptor constants and TTBR0_BADDR_MASK into
kernel/arch/arm64/mm/user_pte.tkb (#1562) leaves the QEMU and RPi5 release
kernel.elf, kernel-shell.elf, images and every separately compiled object
byte-identical against `465108ec2`. main.o differs only in the order of
the seven `.rodata.<const>` sections (same names and sizes), the call
graphs only in shifted line numbers, the depfiles in the one new file, and
kernel-debug.elf disassembles identically, differing only in
`.debug_info` and `.debug_line` sizes (under 6 bytes each).

## User walk shape and root-register decode in kernel/arch (#1590)

Moving USER_LEAF_TABLE_COUNT, USER_LEAF_ENTRY_COUNT, USER_SPACE_PAGE_COUNT
and the TTBR0 decode (mmu_root_table_of) into kernel/arch/arm64/mm/mmu.tkb,
and renaming mmu_user_l3_* to mmu_user_leaf_*, leaves the code of both
release kernels unchanged. Against `4c96aea66`, QEMU and RPi5 kernel.elf
and kernel-shell.elf have identical .text, .rodata, .data and .bss bytes
and identical disassembly with symbol names masked; they differ in the
symbol names and in .eh_frame (QEMU 4 bytes smaller, RPi5 4 bytes larger:
the linker's padding of the last record, since main.o carries one more,
discarded, FDE). `scripts/space_delta.py` reports no data/BSS or
read-only symbol size change and unchanged usable_ram_start (QEMU
0x40238000, RPi5 0x7e8000). main.o adds only the 20-byte out-of-line copy
of the inline mmu_root_table_of, which --gc-sections drops. The debug
builds do not inline it: kernel-debug.elf .text grows by 32 bytes on both
targets (mmu_root_table_of 20 bytes, kernel_process_root_authorities_check
200 to 208 bytes). Of the RPi5 hardware fixtures only gem-tx window-closed
changes: its .eh_frame grows 4 bytes, shifting its .got and .data by 8;
its .text is unchanged apart from those address operands.

Re-measured under LLVM 20 after the rebase onto `d9e897ff2` (#1596/#1597),
with `scripts/space_delta.py origin/main`: llvm-size text (which counts
.eh_frame) grows 4 bytes on both targets (QEMU 919516 to 919520, RPi5
4314356 to 4314360), data is unchanged, and no data/BSS or read-only
symbol changes size. RPi5 BSS falls 4096 bytes (1871872 to 1867776) with
no symbol changed: the .bss start page alignment, the reverse of the 4096
bytes #1597 recorded. usable_ram_start is unchanged (QEMU 0x40230000, RPi5
0x7e8000) and the memory map check passes.

## #1599 comment-only reuse

Issue #1599 corrects a comment in `lib/llvm_ext.ml` (the #1596 stub headers
were LLVM 19). No code, layout or code generation changes, so the #1590
LLVM 20 measurement against d9e897ff2 is reused.

## #1621 Makefile comment-only reuse

Issue #1621 adds trust classes to the trusted-base inventory script. The
only production-scope change is a comment above the Makefile's
`trustedbasecheck` rule; no kernel source, layout or code generation
changes, so the #638 R2 measurement in `docs/TASKMUTEX_ADAPTIVE_SPACE.md`
is reused.

## #1631 FPGA i9 board targets (reuse)

The root Makefile gains only the non-aggregate `fpga-i9-*` and `fpga-hw-ci`
targets, which call `scripts/fpga_i9.sh`. No kernel source, compiler source,
build flag or kernel recipe changes, so neither production kernel's bytes nor
layout can move; the measurement recorded on main at the rebase base stands.

## 2026-12-10 #1630 production and test roots (incremental, measured)

`python3 scripts/space_delta.py origin/main` at 4f4f7152 against the #1630
branch, standard linked test images (`kernel.elf`, which every lane boots):
QEMU text 927040 -> 927352 (+312 B), RPi5 text 4322224 -> 4322532 (+308 B);
data, BSS, read-only symbols and `usable_ram_start` unchanged. The growth is
the split's call boundaries (`kernel_init_process_start`'s start result,
`kernel_idle_test_probes`, `kernel_platform_boot_start`). The new
`kernel-production.elf` images are built and checked per land but are not a
measured configuration here. Accepted.

## Width-neutral exec inode, trace delta and control bounds (#1559, D13)

Measured with `scripts/space_delta.py` under LLVM 20 against origin/main
60073e462, which already includes #1585's owner word (same figures as on 4f4f7152b
and b5b2dfffc). Text grows by 16 B
on QEMU and 32 B on RPi5. Initialized data does not change. BSS grows by
8192 B on both targets, and all of it is in `log_ring_trace_cpus` (40992
-> 49184 B). Each trace event gains an 8-byte delta word, so the tag no
longer needs bits 32 and up. usable_ram_start does not change on either
target. `ProcessRecord` stays at 2728 B in the QEMU debug DWARF, the same
as the base, because `exec_inode` (u32) sits in alignment padding before
`affinity_mask`. A 16 KiB pool chunk still holds six records. An earlier
placement after `command_line_length` made the record 2752 B, which left
room for only five records per chunk. No read-only symbol changes size.
Runtime and stack watermarks were not measured. The maintainer accepted
the trace word as the cost of D13 (2).

## #1585 rest: omit-mask width and epoch bound (incremental, measured)

`scripts/space_delta.py 80155293d` on the two production kernels: text,
data, BSS, read-only symbols and `usable_ram_start` are unchanged on QEMU
and RPi5 (the static_assert emits no code; the bound test replaces a
constant compare). Next trigger: the next change to kernel sources, layout,
allocators or compiler code generation.

## 2026-12-10 #1611 and #1609 arch fixture constants and leaf/branch names (incremental, measured)

`python3 scripts/space_delta.py origin/main` at 2b2af454 against the branch,
standard linked test images (`kernel.elf`): QEMU text 927664 and RPi5 text
4322860 unchanged; data, BSS, read-only symbols and `usable_ram_start`
unchanged. The only symbol difference is the rename of the two 24-byte
leaf-table pool globals. Accepted.

## 2026-12-10 #1644 arch decoding of the user fault syndrome (incremental, measured)

`python3 scripts/space_delta.py issue-1611` (the branch base, 36d5d63c0)
on the standard linked test images (`kernel.elf`): QEMU text 927664
unchanged; RPi5 text 4322860 -> 4322892 (+32 B, the inlined
UserFaultKind decode and match in the data-abort path). Data, BSS,
read-only symbols and `usable_ram_start` unchanged on both. Accepted.

## #1565 fixed-width literal rejection (incremental, measured)

`python3 scripts/space_delta.py origin/main` at 9ce10d5d5 against the #1565
branch: QEMU text 929892 and RPi5 text 4325168 on both sides; data, BSS,
read-only symbols and `usable_ram_start` unchanged. The compiler change only
adds a type error; its one rejected site was in linux_user, not the kernel.

## #1588 compile-phase report (reuse)

`bin/main.ml` gains `--internal-report-phase`, which records the phase being
entered in a reference and prints it at exit only under the flag; the
Makefile's `riscv32-compile-check` recipe gains a `phase-control` step. No
kernel source, layout, kernel recipe or code generation changes, so neither
production kernel's bytes can move and the #1565 measurement stands.

## #1560 u64 ticks behind the arch timer API (incremental, measured)

`scripts/space_delta.py` against origin/main 2b2af4540 on the two production
kernels: text +308 B on QEMU (927664 -> 927972) and +308 B on RPi5
(4322860 -> 4323168); data, BSS, read-only symbols and `usable_ram_start`
unchanged. On AArch64 a u64 is the register a usize was and an AtomicU64 the
same single word, so no record, global or allocation changed size; the text
is the checked u64 add/multiply (kernel/lib/checked_u64.tkb) and the u64
print helpers the usize ones now delegate to. Accepted. On RV32 the tick
cells double from 4 to 8 bytes, which the RISC-V port (#50) measures. Next
trigger: the next change to kernel sources, layout, allocators or compiler
code generation.

## #1646 arch-neutral counter callers on the u64 timer API (incremental, measured)

`scripts/space_delta.py` against issue-1560 b21b4d16d on the two production
kernels: text -256 B on QEMU (927972 -> 927716) and -208 B on RPi5
(4323168 -> 4322960); data, BSS, read-only symbols and `usable_ram_start`
unchanged. The i64 reads became the same `mrs` as u64 and signed compares
became unsigned ones; the few bytes saved are sign-handling the i64
deadline and retransmit paths no longer need. Accepted. Next trigger: the
next change to kernel sources, layout, allocators or compiler code
generation.

## #1560 + #1646 rebased onto 9ce10d5d5 (incremental, measured)

`scripts/space_delta.py origin/main` (9ce10d5d5) on the two production
kernels for the stacked #1560 and #1646 branch: text +68 B on QEMU
(929892 -> 929960) and +100 B on RPi5 (4325168 -> 4325268); data, BSS,
read-only symbols and `usable_ram_start` unchanged. The checked u64 helpers
#1560 added outweigh the unsigned compares #1646 saves. Accepted. Next
trigger: the next change to kernel sources, layout, allocators or compiler
code generation.

## #1560 + #1646 rebased onto 3613f3d04 (incremental, measured)

`scripts/space_delta.py origin/main` (3613f3d04): text +68 B on QEMU
(930684 -> 930752) and +100 B on RPi5 (4325960 -> 4326060); data, BSS,
read-only symbols and `usable_ram_start` unchanged. The same delta as on
9ce10d5d5. Accepted.

## #1560 + #1646 rebased onto db02a7c79 (incremental, measured)

`scripts/space_delta.py origin/main` (db02a7c79): text +68 B on QEMU
(930684 -> 930752) and +100 B on RPi5 (4325960 -> 4326060); data, BSS,
read-only symbols and `usable_ram_start` unchanged, the same delta as on
3613f3d04. Accepted.

## #1657 usb-root QEMU check (reuse)

The Makefile gains the host-only `usb-root-qemu-check` target and a `build`
prerequisite on `linux-reference-qemu` and `linux-reference-rpi5`; the Linux
reference scripts gain `/linux-release`. No kernel source, layout, kernel
recipe or code generation changes, so the latest measured review on main
(#1560 + #1646) stands.
## #1639, #1627 and #1638 first slice review

Against origin/main df5212307, `scripts/space_delta.py` shows text +192 B on
both QEMU (928088 -> 928280) and RPi5 (4323332 -> 4323524) test kernels; data,
BSS, read-only symbols and usable_ram_start are unchanged. The fd refcount
probe moved to a kernel-test file, so the production images no longer link
its secondary side. A measure-only production QEMU boot reached ash readiness
at 988.8 ms.

## #1638 second slice review

Against 01b9bc898 (issue-1639), `scripts/space_delta.py` shows text +288 B on
QEMU (928280 -> 928568) and +304 B on RPi5 (4323524 -> 4323828) test kernels;
data, BSS, read-only symbols and usable_ram_start are unchanged. The fd table
and TCP boot probes moved to kernel-test files, so the production images no
longer carry them. A measure-only production QEMU boot reached ash readiness
at 947.3 ms.

## #1638 third slice and rebase onto 216d6065 review

Against origin/main 216d6065c, `scripts/space_delta.py` shows text +480 B on
QEMU (930148 -> 930628) and +464 B on RPi5 (4325424 -> 4325888) test kernels
for the whole branch (#1639, #1627 and three #1638 slices); data, BSS,
read-only symbols and usable_ram_start are unchanged. The third slice moved
the syscall subset probe and the no-task TaskMutex spin count out of
production files.
A measure-only production QEMU boot reached ash readiness at 981.9 ms.

## #1638 slices rebased onto 3b7f6574 review

Against origin/main 3b7f6574a, `scripts/space_delta.py` shows text +480 B on
QEMU (930752 -> 931232) and +432 B on RPi5 (4326060 -> 4326492) test kernels
for the whole branch (#1639, #1627 and three #1638 slices); data, BSS,
read-only symbols and usable_ram_start are unchanged. The third slice moved
the syscall subset probe and the no-task TaskMutex spin count out of
production files.
kernelcheck-qemu passed on the rebased head; the production boot was measured before this rebase (981.9 ms).
## #1563 ELF32 validator (reuse)

`kernel/fs/elf32.tkb` is new and imported by no kernel image root; only
`linux_user/elf32_validate` and the riscv32 standalone compile check use it.
The Makefile gains that linux_user test and its prerequisite line, and
`scripts/buildcheck_riscv32_compile.py` an external-entry list. No linked
kernel source, layout, kernel recipe or code generation changes, so neither
production kernel's bytes can move and the #1560 + #1646 measurement stands.

## #1655 defects-md Makefile target (reuse)

The root Makefile gains only the non-aggregate `defects-md` target, which
writes a defect listing with `scripts/check_defect_ledger.py --list`. No
kernel source, compiler source, build flag or kernel recipe changes, so
neither production kernel's bytes nor layout can move; the measurement
recorded on main at the rebase base stands.

## #1556 RISC-V tier runner (reuse)

The root Makefile gains only the non-aggregate `riscv-tier` target, which
runs the make targets `scripts/riscv_tier.py --lanes` lists; host scripts
and docs change. No kernel source, compiler source, build flag or kernel
recipe changes, so neither production kernel's bytes nor layout can move;
the measurement recorded on main at the rebase base (5d50b0027) stands.

## #1563 user ABI descriptor (measured)

`scripts/space_delta.py issue-1563` on 31de88e53: text 930752 -> 930872 B
(+120) on QEMU and 4326060 -> 4326180 B (+120) on RPi5; data, BSS,
read-only symbols and `usable_ram_start` unchanged. The process stack word
store/load and the six iovec reads now go through the user ABI descriptor
(`user_abi_current()` is Lp64 on AArch64); the cost is the ABI dispatch the
compiler keeps. Accepted: it is what lets the same code build the ilp32
stack and iovec layout for RV32.

## #1563 user ABI descriptor, layouts split out (measured)

`scripts/space_delta.py origin/main` on 86d903c10 against fbed058fb: text
931232 -> 931356 B (+124) on QEMU and 4326492 -> 4326608 B (+116) on RPi5;
data unchanged; BSS unchanged on QEMU and 4096 B lower on RPi5 with no
data/BSS symbol changing size (section alignment padding); read-only
symbols and `usable_ram_start` unchanged on both. Moving the unused layout
functions to kernel/lib/user_abi_layout.tkb removes no linked byte (they
were never reached). Accepted, as in the section above.

## #1668 riscvcheck allcheck lane (reuse)

The root Makefile gains the `riscvcheck` lane, which runs the existing
host-only `riscv32-bare-qemu` test program (not a production kernel) or
writes a skip receipt, and allcheck/cicheck name it. No kernel source,
compiler source, build flag or kernel recipe changes, so neither
production kernel's bytes nor layout can move; the measurement recorded on
main at the rebase base stands.

## #1563 rt_sigaction and timespec per user ABI (measured)

`scripts/space_delta.py origin/main` on cca5734ca against 56d89aa08: text
931356 -> 932596 B (+1240) on QEMU and 4326608 -> 4327848 B (+1240) on
RPi5; data, BSS, read-only symbols and `usable_ram_start` unchanged. The
cost is the new out-of-line helpers (syscall_timespec_read,
syscall_sigaction_read/write, user_write_word) with their ABI dispatch and
the descriptor calls, which the compiler does not fold for the constant
Lp64. Accepted for the RISC-V port: the same code reads the ilp32 layouts.
Folding the dispatch when user_abi_current() is a constant would recover
most of it (a compiler optimisation, not pursued here).

## #1669 #[expect] attribute and fd_number lint (reuse)

The parser accepts `#[expect(<lint>, reason = "...")]` and checks the
`fd_number` lint on each parsed file; neither changes type checking or code
generation. The one kernel edit replaces a comment marker in
kernel/kernel/fd_table.tkb with the attribute before the same `if`, so the
lowered statement is identical. No production kernel byte or layout can
move; the measurement recorded on main at the rebase base stands.

## #1553 AtomicWord bare-metal riscv32 test (measured)

kernel/tests/riscv32_bare/ gains atomic_test.tkb, a test program (not a
production kernel) that virt.tkb and soc_i9.tkb print before their hello
line, and the riscv32-bare runner checks it with a fetch-add mutant
control. `scripts/space_delta.py origin/main` on the branch against
ebdbac7c4: text, data, BSS, read-only and data/BSS symbols and
`usable_ram_start` identical on QEMU and RPi5 (text 932596 and 4327848 B).

## #1563 itimerval per user ABI, inline getters (measured)

`scripts/space_delta.py origin/main` on d5818f74c against aeeb621c9: text
932596 -> 931756 B (-840) on QEMU and 4327848 -> 4327024 B (-824) on RPi5;
data, BSS, read-only symbols and `usable_ram_start` unchanged. Making the
user ABI getters inline lets LLVM fold them for the constant Lp64 (they
were out-of-line calls); the itimerval change itself is size-neutral.
This recovers most of slice 3's +1240 B without #1670. Accepted.

## #1563 syscall number map and stack_t per user ABI (measured)

`scripts/space_delta.py origin/main` on 761125e04 against 8a13362ad: text,
data, BSS, read-only symbols and `usable_ram_start` unchanged on QEMU
(text 931756 B) and RPi5 (text 4327024 B). The AArch64 number map is an
inline identity and the stack_t getters fold for the constant Lp64; the
rv32 table is outside the kernel closure. Accepted.

## #1563 AT_PHENT, execve argv words, register-pair lengths (measured)

`scripts/space_delta.py origin/main` on a43f2eb86 against 5c852ceee: text
931756 -> 931752 B (-4) on QEMU and 4327024 -> 4327028 B (+4) on RPi5
(instruction selection around the folded constant-ABI branches); data,
BSS, read-only symbols and `usable_ram_start` unchanged. Accepted.

## #1563 llseek result through a pointer (measured)

`scripts/space_delta.py origin/main` on a286937e4 against d10426714: text
931752 -> 931804 B (+52) on QEMU and 4327028 -> 4327056 B (+28) on RPi5;
data, BSS, read-only symbols and `usable_ram_start` unchanged. The
constant-Lp64 seek argument selection and result write fold; the remaining
bytes are the extra `result` argument of `syscall_with_position` at its six
call sites and the Seek-mode test before its final retirement. Accepted.

## #1645/#1652 const initializer message and folded-width rejection (measured)

`scripts/space_delta.py origin/main` on a286ae300 against 1e12c2294: text,
data, BSS, read-only symbols and `usable_ram_start` unchanged on QEMU
(text 931804 B) and RPi5 (text 4327056 B). Both changes only add compile
errors (a parser error production and a type error); no kernel site was
rejected and code generation is untouched. Accepted.

## #1653 parenthesized `a op b as T` sites (measured)

`scripts/space_delta.py origin/main` on cabf2a4ec against 34540b17c: text
931804 -> 931788 B (-16) on QEMU, unchanged on RPi5 (4327056 B); data,
BSS, read-only symbols and `usable_ram_start` unchanged. The rule only adds
a type error; of the five kernel sites it rejected, wait_status and icmp now
cast the operand before adding (computing in the wider type), which drops
narrow-width masking on QEMU. The others only gained parentheses. Accepted.

## #1638 process.tkb boot evidence predicates leave production files (measured)

`scripts/space_delta.py origin/main` on 65abc9704 against a8dd553c4: text
931788 B unchanged on QEMU, 4327056 -> 4327024 B (-32) on RPi5; data, BSS,
read-only symbols and `usable_ram_start` unchanged. Four functions
(scheduler acceptance, UART block and clone evidence, schedulable count)
moved to the kernel-test file kernel/kernel/process_evidence.tkb; the code
is the same, only its file and link order changed. The production images
(kernel-production.elf: QEMU text 698200 B, RPi5 4092664 B) already dropped
these unused functions at link time, so the move removes them from the
production compile closure, not from the linked bytes. Accepted.

## riscv32 trap lowering (#1671, 2026-12-12)

The compiler gained a riscv32 `exception_entry` / `exception_restore`
lowering and four Sstc CSR builtins; the AArch64 path was only renamed.
`scripts/space_delta.py` against origin/main: both production kernels are
unchanged (QEMU text 931940, data 4728, bss 1376256, usable RAM start
0x40238000; RPi5 text 4327152, data 5704, bss 1871872, usable RAM start
0x7f0000), and no data, BSS or read-only symbol changed size. The riscv32
harness image is test-only and has no workload to measure yet.

## #1669 poll and pool lints (reuse)

Two more #1669 slices move the fixture poll-bound rules (unbounded_poll,
silent_poll_end) and the pool release-path rule (unreleased_pool, on every compilation per
D59) into the compiler front end. The
three kernel edits replace `// poll-bound:` comments with attributes on the
same loops; no statement, type or code generation changes, so neither
production kernel's bytes nor layout can move. The measurement recorded on
main at the rebase base stands.

## riscv32 U-mode entry and Sv32 harness (#1671 slice b, 2026-12-12)

The riscv32 trap lowering gained the sscratch user-entry convention, and
kernel/arch/riscv/boot/fdt_timebase.tkb reads the FDT timebase
(compiled only for riscv32 and linux_user/fdt). Sv32 primitives
(kernel/arch/riscv/mm/sv32.tkb) and the user program are linked only into the
riscv32 test harness. `scripts/space_delta.py` against origin/main: both
production kernels are unchanged (QEMU text 931940, data 4728, bss 1376256,
usable RAM start 0x40238000; RPi5 text 4327152, data 5704, bss 1871872,
usable RAM start 0x7f0000), and no data, BSS or read-only symbol changed
size. kernel/boot/fdt.tkb only lost an unused reader and widened five helpers to private(riscv_fdt); production-unused rows (qemu 6, rpi5 3) hold. Accepted.

## #1669 peer-window, wall-clock and fixed-core lints (reuse)

The last #1669 slices move peer_window_clock, wall_clock_hold (with
peer_window_bound) and fixed_core into the compiler front end. The kernel
edits add #[expect] attributes before existing statements and functions and
replace core-role and peer-window-ok comments; no statement, type or code
generation changes, so neither production kernel's bytes nor layout can
move. The measurement recorded on main at the rebase base stands.

## riscv32 SSWI IPI ring (#1671 slice d, 2026-12-12)

The compiler gained one instruction row (`csrw_sip`); the riscv32 harness
gained kernel/arch/riscv/kernel/ipi.tkb, a hart counter in the riscv-only
kernel/arch/riscv/boot/fdt_timebase.tkb and secondary-hart entry code. No
production kernel compiles any of it. `scripts/space_delta.py` against
origin/main 82c1c7509: QEMU text 930836, data 4728, bss 1376256, usable RAM
start 0x40238000; RPi5 text 4326040, data 5704, bss 1875968, usable RAM start
0x7f0000, all unchanged, and no data, BSS or read-only symbol changed size.
Accepted.

## riscv32 tp hart id and per-hart timers (#1675 slice e, 2026-12-12)

The riscv32 exception lowering gained the tp reload/store through the
frame's kernel_tp word and one instruction row (`read_tp`); the riscv32
harness counts timer ticks per hart. The AArch64 lowering is untouched and
no production kernel compiles the riscv32 files. `scripts/space_delta.py`
against origin/main 3f45b37ef: QEMU text 930836, data 4728, bss 1376256,
usable RAM start 0x40238000; RPi5 text 4325976, data 5704, bss 1875968,
usable RAM start 0x7f0000, all unchanged, and no data, BSS or read-only
symbol changed size. Accepted.

## #1666 fan and thermal (measured on 3eaf9b045)

`scripts/space_delta.py` against 3eaf9b045, standard linked kernels. QEMU
gains /proc/takibi fan and thermal entries that render "none"; RPi5 also gains
the GPIO45 fan control and the AVS monitor read.

| | qemu base | qemu change | rpi5 base | rpi5 change |
| --- | --- | --- | --- | --- |
| production text | 697380 | 698644 | 4092100 | 4094220 |
| production data | 3152 | 3152 | 4128 | 4144 |
| production bss | 1343488 | 1343488 | 1814528 | 1810432 |
| usable_ram_start | 0x40238000 | 0x40238000 | 0x7f0000 | 0x7f0000 |

Production text grows by 1264 bytes (QEMU) and 2120 bytes (RPi5). The new
data is the AVS monitor handle (8 bytes) and its BootOnce (16), both RPi5 only.
RPi5 BSS is 4096 bytes smaller. That is page alignment from the moved layout,
not a saving. The usable RAM start and page reservations are unchanged, and
there is no allocation and no new lifetime. Accepted as is.

## #1732 PID 1 signal exemption (measured on fc5aece73)

`scripts/space_delta.py` against fc5aece73. One comparison in
`process_signal_terminates`. Production text grows by 16 bytes (QEMU) and
32 bytes (RPi5). Data, BSS, the read-only symbols and usable_ram_start are
unchanged, and there is no allocation or lifetime change. Accepted.

## #1666 fan off drives GPIO45 high (measured on 413fe03b7)

`scripts/space_delta.py` against 413fe03b7. RPi5 text shrinks by 64 bytes
in both the test and the production image (production 4088056 -> 4087992):
"off" now reuses the RIO output path instead of a separate release sequence.
Data, BSS, read-only symbols and usable_ram_start are unchanged; the QEMU
images are byte-identical. Accepted.

## #1835 FPGA i9 HDMI board targets (reuse)

The root Makefile gains only the non-aggregate `fpga-i9-hdmi-dvi` and
`fpga-i9-hdmi-fb` targets, which call `scripts/fpga_i9.sh`. No kernel
source, compiler source, build flag or kernel recipe changes, so neither
production kernel's bytes nor layout can move; the #1802 slice 2 measurement on
main stands.

## #1834 model-action comment reuse

Issue #1834 adds three `// model action:` comments in
`kernel_process_child_exit` (kernel/kernel/process.tkb), above its calls of
`kernel_process_exit_reserved`. Comments only: the compiler's body hash of
the function is unchanged (the model-function-map stamps still match), so no
code, layout or code generation changes, and #1802 slice 2's measurement
(5d6577cc1) is reused.

## #1838 FPGA i9 hdmi bitstream stamp check (reuse)

The root Makefile's `hardware-lock-check` recipe gains one host script
(`scripts/check_fpga_i9_stamp.sh`); `scripts/fpga_i9.sh` and the new
`scripts/fpga_i9_stamp.sh` change only board-lane shell. No kernel source,
compiler source, build flag or kernel recipe changes, so neither production
kernel's bytes nor layout can move; the #1802 slice 2 measurement on main
stands.

## #1671 riscv32 Sv32 fault stval check (reuse)

`riscv_user_fault` in the riscv32 harness root
(kernel/tests/riscv32_kernel/boot.tkb) now compares stval and prints one
more FAIL line; `scripts/run_riscv32_kernel_qemutest.py` gains one control.
Neither QEMU nor RPi5 AArch64 kernel links that root, so neither production
kernel's bytes nor layout can move; the #1802 slice 2 measurement on main
stands.

## AArch64 tick without core-0 SEV (#1675, 2026-12-17)

timer_irq_handler drops its cpu_id() test and SEV; usb_await_event bounds
its wait by counter time (timer_tick_period()) instead of an iteration
count. `scripts/space_delta.py` against origin/main 945fbe0f4: test images QEMU
text 935408 -> 935388 (-20), RPi5 4350388 -> 4350360 (-28); production
images QEMU text 691032 -> 691012 (-20), RPi5 4105072 -> 4105076 (+4);
data, BSS and usable RAM start unchanged on both, and no data, BSS or
read-only symbol changed size. Production image bytes differ (code
shift after the removed instructions). Accepted.

## Early security-list report review (#1849)

Against origin/main eff6ba10f, built in a detached worktree by
`scripts/space_delta.py`: text, data, BSS and usable RAM start are
unchanged on QEMU and RPi5, for both the test images and the production
images, and no data, BSS or read-only symbol changed size. Production image
bytes differ (112 bytes on QEMU, 117 on RPi5, at equal lengths): the
security_floor_degrade call now passes the borrowed BootPhase token. The
test driver's report moved from the common probes to just after
boot_phase_end, which costs no space.

## Path-matched /dev/null (#1846, 2026-12-18)

A NullDevice fd kind, its open, read and write branches, and the image
recipe no longer copying a regular file to /dev/null. Measured with
llvm-size-20 and llvm-nm-20 against an origin/main worktree (space_delta.py's
own base build hit a fresh-tree parallel link race on rpi5 peer_read.elf;
a second make in the same tree built it). Text (bytes): test QEMU
936228 -> 937060 (+832), RPi5 4355496 -> 4359256 (+3760, of which .text
+704 and .rodata +2928 from the embedded image and strings); production
QEMU 690916 -> 691748 (+832), RPi5 4109316 -> 4113076 (+3760). Data
unchanged; usable RAM start unchanged on all four images. Accepted.

## 2026-12-18 #1793 bare RST through the TCP routing step (incremental, measured)

`scripts/space_delta.py origin/main` at 6bdd8e6ef against the #1793 branch:
test-image text +48 B on QEMU (934928 -> 934976) and +32 B on RPi5
(4365708 -> 4365740); production text +48 B QEMU and +32 B RPi5. Data,
BSS and `usable_ram_start` are unchanged on both. The growth is the
second flag test at the top of `tcp_route_received_segment` and the
reordered EL0 fixture step; the RPi5 read-only `usb_provision_container`
(the packed user image) shrinks 3369525 -> 3369496 B with the fixture
binary. No storage or allocation changes. Accepted.

## 2026-12-18 #1794 accept peer address (incremental, measured)

`python3 scripts/space_delta.py origin/main` at fc94609a0: production text
+488 bytes on QEMU and +984 bytes on RPi5, the RPi5 figure including 497
bytes of the packed ext2 image that carries the larger EL0 payload. Data
and usable RAM starts are unchanged; RPi5 production BSS is 4096 bytes
smaller from page alignment. The 16-byte sockaddr is a stack local in the
accept arm; no static storage, pool or allocator changed. Accepted.

## #1854 buildcheck pass cache (reuse)

The root Makefile exports TAKIBI_PASS_CACHE for a top-level worker make, turns
it off in allcheck and cicheck, and runs the four overlay buildchecks through
scripts/overlay_pass_cache.py. No kernel source, layout, kernel recipe or
code generation changes, so the latest measured review on main stands.

## #1877 wall_clock_hold body-exit form (measured)

Issue #1877 extends the wall_clock_hold lint to a loop that leaves on a
wall-clock `if`, and declares six kernel loops with attributes.
`scripts/space_delta.py` against b14c3eb85: qemu and rpi5 production
image bytes identical, `usable_ram_start` unchanged.

## #1879 slowcheck recipe-order reuse

Issue #1879 moves slowcheck's worker land wait after its lane timing begin
so the wait is charged to its receipt. The only production-scope change is
that recipe order in the root Makefile; no kernel source, layout or code
generation changes, so the current checkpoint measurement is reused.

## #1879 slowcheck recipe-order reuse

Issue #1879 moves slowcheck's worker land wait after its lane timing begin
so the wait is charged to its receipt. The only production-scope change is
that recipe order in the root Makefile; no kernel source, layout or code
generation changes, so the current checkpoint measurement is reused.

## #1891 modelcheck recipe-order reuse

Issue #1891 moves modelcheck's worker land wait after its lane timing begin,
as #1879 did for slowcheck. The only production-scope change is that recipe
order in the root Makefile; no kernel source, layout or code generation
changes, so the current checkpoint measurement is reused.

## #1899 production boot lease-order reuse

Issue #1899 makes the production QEMU boot recipe take its vCPU lease
before its timeout starts. The only production-scope change is that recipe
in the root Makefile; no kernel source, layout or code generation changes,
so the current checkpoint measurement is reused.

## #1854 worker lane selection (reuse)

The root Makefile gains the worker-gates target (scripts/worker_lane_select.py).
No kernel source, layout, kernel recipe or code generation changes, so the
latest measured review on main stands.

## #1899 production boot lease-order reuse

Issue #1899 makes the production QEMU boot recipe take its vCPU lease
before its timeout starts. The only production-scope change is that recipe
in the root Makefile; no kernel source, layout or code generation changes,
so the current checkpoint measurement is reused.

## #1899 production boot lease-order reuse

Issue #1899 makes the production QEMU boot recipe take its vCPU lease
before its timeout starts. The only production-scope change is that recipe
in the root Makefile; no kernel source, layout or code generation changes,
so the current checkpoint measurement is reused.

## #1899 production boot lease-order reuse

Issue #1899 makes the production QEMU boot recipe take its vCPU lease
before its timeout starts. The only production-scope change is that recipe
in the root Makefile; no kernel source, layout or code generation changes,
so the current checkpoint measurement is reused.

## #1899 production boot lease-order reuse

Issue #1899 makes the production QEMU boot recipe take its vCPU lease
before its timeout starts. The only production-scope change is that recipe
in the root Makefile; no kernel source, layout or code generation changes,
so the current checkpoint measurement is reused.

## #1601 riscv atomic_u64 (reuse)

Issue #1601 adds kernel/arch/riscv/kernel/atomic_u64.tkb, which neither the
QEMU nor the RPi5 AArch64 kernel links (it is selected only by
`--arch-dir kernel/arch/riscv`), and corrects the header comment of
kernel/arch/arm64/kernel/atomic_u64.tkb. Comments only on the AArch64 side:
no code, layout or code generation changes, so the latest measured review
on main stands.

## #1899 production boot lease-order reuse

Issue #1899 makes the production QEMU boot recipe take its vCPU lease
before its timeout starts. The only production-scope change is that recipe
in the root Makefile; no kernel source, layout or code generation changes,
so the current checkpoint measurement is reused.

## #1690 hardware-formal-rv32 target (reuse)

The root Makefile gains only the non-aggregate `hardware-formal-rv32` target,
which calls `scripts/hardware_formal_rv32.sh` (riscv-formal in the
takibi-hardware checkout). No kernel source, compiler source, build flag or
kernel recipe changes, so neither production kernel's bytes nor layout can
move; the measurement recorded on main at the rebase base stands.

## #1827 RPi5 fan tach bank fix (measured)

Issue #1827 moves the fan tach read from RP1 RIO bank 0 bit 29 to bank 1
bit 1 and the GPIO29 pad from 0x78 to 0x4008. space_delta.py against
origin/main: qemu unchanged with identical production bytes; rpi5 text
+32 B in both images, data, BSS and usable_ram_start unchanged.

## #1799 Makefile variable rename (reuse)

The Makefile's `KERNEL_RPI5_SHELL_ELF` becomes `KERNEL_RPI5_TEST_SHELL_ELF`
(same path, same recipe) so it no longer replaces the runner override in a
sub-make; host scripts change. No kernel source, layout, recipe command or
code generation changes, so the latest measured review on main (#1841 slice
6c and #1929) stands.
## #1933 riscv core frontier and no-store witness (reuse)

Issue #1933's own head: process.tkb, profile_session.tkb and syscall.tkb
use kernel/arch/@/kernel/debug_uart.tkb, which on arm64 only uses
pl011.tkb, so the arm64 closure is unchanged; the rest is
scripts/buildcheck_riscv32_compile.py. The stack measurement recorded
with #1928 (space_delta: both production images byte-identical) covers it.
## #1928 riscv32 SoC harness exception evidence (reuse)

Issue #1928 makes the riscv32 SoC test harness
(kernel/tests/riscv32_kernel_soc/harness.tkb) report an unexpected trap
through riscv_exception_evidence and adds a runner control. Neither the
arm64 production or test kernels nor any shared kernel source changes; the
riscv32 SoC image is test-only with no workload to measure, so #1844 slice
3's measurement is reused.

## #1933 neutral console users through debug_uart.tkb (measured)

Issue #1933 makes process.tkb, profile_session.tkb and syscall.tkb use
kernel/arch/@/kernel/debug_uart.tkb (pl011.tkb on arm64) instead of naming
pl011.tkb, and adds ns16550.tkb's uart_tx_busy (riscv only).
`scripts/space_delta.py origin/main` on the stack (#1844 slice 3, #1933,
#1928) over origin/main 6c8bd7234: test and production sizes unchanged on
both targets, no data, BSS or read-only symbol size change, usable RAM
starts unchanged, and both production images byte-identical.

Issue #1934 makes kernel/printk/log.tkb use kernel/arch/@/kernel/console.tkb
(a one-line forward to pl011.tkb on arm64) instead of naming pl011.tkb; the
ns16550 console code is riscv only. `scripts/space_delta.py ab696b9c9` (the
stack's base): test and production sizes unchanged on both targets, no data,
BSS or read-only symbol size change, usable RAM starts unchanged, and both
production images byte-identical.

Issues #1940, #1941 and #1942 (stacked on #1934, rebased onto 8e1e358b0) route every
ns16550 LSR read through one BI-latching accessor (riscv only), move
platform_uart_common.tkb from kernel/arch/@/kernel/ to
kernel/drivers/serial/ (used by both arm64 platforms), and add the SoC
console probe (test only). `scripts/space_delta.py 8e1e358b0`: test and
production sizes unchanged on both targets, no data, BSS or read-only
symbol size change, usable RAM starts unchanged, and both production
images byte-identical.

## #1949 kernel ELF freshness closure (reuse)

The root Makefile gains `record_inputs`, which writes each kernel recipe's
`$^` to `$@.inputs` for the stale-kernel guard. No kernel source, layout,
linker flag or code generation changes, so the #1938/#1939 measurement is
reused; the kernel and ext2 reproducibility build checks pass.

## #1957 (B) slice 1 wait-queue primitive (reuse)

Issue #1957 adds `kernel/lib/wait_queue.tkb`, which no kernel source uses
yet (it is in `KERNEL_UNUSED_EXEMPT`; `linux_user/wait_queue` drives it).
`scripts/space_delta.py e87ef4757` reports both test and production images
byte-identical on qemu and rpi5 (text, data, BSS and usable_ram_start
unchanged), so the measurement at the base stands. The first wake source
that embeds a `WaitQueueHead` (64 bytes per record) is measured then.

## #1971 linux_user arch-file host tests (reuse)

The only production-scope change is the root Makefile's linux_user rules:
cache_geometry and riscv_user_pte name their arch files through `use`
instead of LINUX_USER_EXTRA_SRCS, and the riscv DTB cases move to a new
linux_user/riscv_fdt program. No kernel source, layout, linker flag or
code generation changes, so the #1841 slice 9 measurement is reused.

## #1975 CI source-coverage reuse

#1975 changes only the Makefile's cicheck and
coverage recipes, the CI workflow and host scripts; no kernel source, linker
script or compiler code generation changes, so the production images are
those of the previous measured review, which is reused.

## #1762 ppoll readiness by descriptor kind (measured)

Measured with `scripts/space_delta.py origin/main` at 7b5e2277f: test-image text qemu +16 B, rpi5 +896 B; rpi5 bss -4096 B (page alignment); data unchanged; no data/BSS symbol changed size; rpi5 `usb_provision_container` +818 B (the probe in the embedded image); `usable_ram_start` unchanged. Production text qemu +16 B, rpi5 +800 B, data and bss unchanged. Adopted.

## #1980 read/write/fcntl dispatch by descriptor kind (measured)

Measured with `scripts/space_delta.py origin/main` at a3f592682: test-image text qemu +504 B, rpi5 -256 B; data and bss unchanged; no data/BSS symbol changed size; rpi5 `usb_provision_container` -774 B (the ext2 fixture script in the embedded image); `usable_ram_start` unchanged. Production text qemu +504 B, rpi5 -256 B, data and bss unchanged. Adopted.

## #1987/#1988 fstat, lseek and close by descriptor kind (measured)

Measured with `scripts/space_delta.py a71820770` (the #1980 head this branch stacks on): test-image text qemu +536 B, rpi5 +952 B; data and bss unchanged; no data/BSS symbol changed size; rpi5 `usb_provision_container` +296 B (pipe-probe in the embedded image); `usable_ram_start` unchanged. Production text qemu +536 B, rpi5 +952 B, data and bss unchanged. Adopted.

## #1957 slice 2b ppoll in-place sleep on pipe wait queues (measured)

Issue #1957 slice 2b: ppoll with descriptors sleeps in place on its pipes'
wait queues (`ProcessWaitReason::PollTable`), and the ppoll sigmask is
applied. Workload: the maintained QEMU boot and ash lane, whose
`/bin/pipe-probe` and `/bin/signal-boundary` drive the new sleep.
`scripts/space_delta.py` against origin/main 7b5e2277f: data and
`usable_ram_start` unchanged on both targets; text +5864 bytes on qemu
(946988 -> 952852; production 702808 -> 708672) and +5416 on rpi5
(4376952 -> 4382368; production 4132084 -> 4137500), the in-place loop,
the poll table and the pipe walk; BSS unchanged on qemu and -4096 on rpi5
(section alignment); `syscall_test_evidence` 112 -> 120 bytes (one counter).
Dynamic: every pipe embeds a 64-byte `WaitQueueHead` (two pipes still fit a
three-page chunk: 2 x about 4.2 KiB), each process record gains two flags,
and a sleeping ppoll holds 48 words of entry and pipe arrays on its own
kernel stack (the static stack-depth check passes on both kernels). No
allocator, pool size or page reservation changes; adopted as is.

## #1957 slice 2b re-measured on 9f40d06b, with the sigsetsize check (measured)

Same feature and workload as the slice 2b section above, after the rebase
onto #1989 and with ppoll's `sigsetsize` check. `scripts/space_delta.py`
against origin/main 9f40d06b4: text +5880 bytes on qemu (947876 -> 953756;
production 704144 -> 710024) and +6200 on rpi5 (4378088 -> 4384288;
production 4133652 -> 4139852); data and `usable_ram_start` unchanged; BSS
unchanged on qemu and -8192 on rpi5 (section alignment);
`syscall_test_evidence` 112 -> 120. The EL0 test ext2 image keeps 128 free
blocks: `/bin/pipe-probe` holds its size class by sharing one two-pipe wait,
and `/bin/signal-boundary` has 24 bytes left in its last block. The run-time costs
stated above are unchanged. Adopted.

## #2230 port claims of the production boot (reuse)

The only production-scope change is the root Makefile's
`_kernelcheck-production-qemu` recipe, which passes QEMU port numbers to the
host-side runner. No kernel source, layout, linker flag or code generation
changes, so the #1714 measurement is reused.

## #1841 slice 20 the riscv32 process stack window (measured)

Issue #1841 decision D2: a process stack owns an address slot. The slot is
empty on arm64 and a number on riscv32. `scripts/space_delta.py bceec83f1`
(slice 19): `.eh_frame` padding +4 bytes on both qemu images and -4 on both
rpi5 images; data, BSS and `usable_ram_start` unchanged; no data, BSS or
read-only symbol changed size. In the disassembly of all four images only
address operands differ. riscv32, linked by the QEMU harness alone so far:
2 KiB of slot bits and 512 bytes of table addresses in .bss, and one 4 KiB
leaf table per 128 slots for as long as the machine runs (3 for 8 MiB of RAM,
19 for 64 MiB). Adopted.

## #1841 slice 21 riscv32 SSWI reasons and boot memory (measured)

No file that an arm64 image links changes: the kernel sources touched are
under `kernel/arch/riscv`, `kernel/platform/soc_i9` and the riscv32 harness.
The four arm64 images are compared by hash with their base. riscv32: one
reason word per hart (16 bytes) and the DTB address (4 bytes) in .bss, linked
by the QEMU and SoC harnesses. Adopted.

## #2389 z3 time budgets judged by allcheck (reuse)

The only production-scope change is the root Makefile's `allcheck` target,
which sets an environment variable that a host-side check script reads. No
kernel source, layout, linker flag or code generation changes, so the
measurement of #2135 slice C is reused.

## #2322 the RPi5 clock request and the automatic fan (measured)

`scripts/space_delta.py` against 0cf23903d. RPi5 production text grows by 6516
bytes (firmware mailbox driver, `/proc/takibi/clock`, the fan check), QEMU by
1012 (the two `/proc` lines, which report that there is no clock control and
no fan). RPi5 data grows by 88 bytes. Its new storage is a 128-byte property
buffer with a 40-byte owner slot, a 40-byte fan record, and three 8-byte
words; the mark of the AVS monitor shrinks from 16 to 8 bytes. The RPi5 BSS
span is 8192 bytes shorter because its start moves with the text.
`usable_ram_start` is unchanged on both. Nothing is allocated at run time.
Adopted.

## Compiler stack #2234, #2145, #2353, #2340, #1175, #1716, #2400 (measured)

Compiler checks, corrected operand widths, one small kernel function that
holds the `unsafe` for the page metadata records (#2243), and a longer
signal stack probe in the fixture user program (#2393).
`scripts/space_delta.py` against origin/main 2498b3c41: text +48 bytes on
qemu (955760 -> 955808; production 711112 -> 711160) and +528 on rpi5
(4392064 -> 4392592; production 4146788 -> 4147316), of which 498 are
`usb_provision_container`, the packed USB fixture image. Data, every
data and BSS symbol size and `usable_ram_start` are unchanged; the BSS span
of the rpi5 test image is 4096 bytes shorter because its start moves with
the text. No storage,
allocator, pool or stack size changes, so the pool workload is not
repeated. The raw ext2 image stays at 6 MiB. The probe took one block and
`/pad` shrinks from 148 to 132 blocks, because the image had been at the
floor of 128 free blocks. Adopted.

## #1753, #2316, #2399 how a cast extends a value (measured)

The compiler extends an integer by the type it comes from. The QEMU boot
log prints "none" where no network device exists.
`scripts/space_delta.py` against origin/main 4103ae9e1: qemu text +48 bytes
(956824 -> 956872; production 711568 -> 711616), rpi5 text unchanged
(4393656; production 4147724). The new branch of the boot log line is the
only longer function. Data, BSS, every symbol size in them and
`usable_ram_start` are unchanged. No storage, allocator, pool or stack size
changes, so the pool workload is not repeated. Adopted.

## #2013, #2014 copies of by-value aggregates (measured)

The compiler makes a fresh copy where a by-value aggregate was read from a
slot that a later write or call can change.
`scripts/space_delta.py` against c95d81321 (issue #1753): text, data, BSS,
every data symbol and `usable_ram_start` are unchanged on both targets, and
both production images are byte-identical. No kernel function had the shape.
The pool workload is not repeated. Adopted.

## #1628 stage a slides from the riscv32 harness (reuse)

The new kernel sources (`kernel/lib/slide_deck.tkb`,
`kernel/drivers/video/slide_view.tkb`, a harness root), the changed
`kernel/drivers/video/fb.tkb` and its shared test are linked by the riscv32 SoC harness images
alone; no arm64 image names them. The Makefile adds lanes and host checks, no
kernel flag. The slide file is read-only data in the image (461 KB for three
640x480 slides of 16 colours) and is drawn in place, so no slide is held in RAM.
The arm64 measurement is reused.

## #1749 and ten more: one name per binding (measured)

The compiler gives each later binding of a name in a function a name of its
own before checking and code generation.
`scripts/space_delta.py` against main at 198a0c58b: text, data, BSS,
every data symbol and `usable_ram_start` are unchanged on both targets, and
both production images are byte-identical. No kernel function had one of the
shapes. The pool workload is not repeated. Adopted.

## #2322 the fan's report goes to the retained log only (measured)

`kernel_boot_log_only`, one more flag in each CPU's staged line and a boot
check of such a line. `scripts/space_delta.py` against origin/main 4103ae9e1:
text grows by 424 bytes on QEMU and by 456 on RPi5, the same for the
production and the test images. Data, BSS, every data and BSS symbol size and
`usable_ram_start` are unchanged: the flag takes padding. No allocator, pool
or stack size changes. Adopted.

## #2322 the fan's report goes to the retained log only (measured)

`kernel_boot_log_only`, one more flag in each CPU's staged line and a boot
check of such a line. `scripts/space_delta.py` against origin/main 4103ae9e1:
text grows by 424 bytes on QEMU and by 456 on RPi5, the same for the
production and the test images. Data, BSS, every data and BSS symbol size and
`usable_ram_start` are unchanged: the flag takes padding. No allocator, pool
or stack size changes. Adopted.

## #1998 the ext2 fixture image grows from 6 to 8 MiB (measured)

Both fixture images are now one full 8192-block group: 6,291,456 -> 8,388,608
bytes raw. The LZ4 container the RPi5 kernel carries grows by 8,624 bytes
(3,369,586 -> 3,378,210), because the added blocks are `/pad` data that packs
well. Free space stays at 143 and 129 blocks, above the floor of 128.
`scripts/space_delta.py` against origin/main 198a0c58b, together with #2322:
text +432 bytes on QEMU and +9,048 on RPi5, the container included, production
and test images alike. No data or BSS symbol changes size and
`usable_ram_start` is unchanged; RPi5 BSS is 8,192 bytes smaller in alignment
only. The boot copies the image to USB in 128 write commands instead of 96:
232 to 458 ms in five boots, 158 to 436 ms in 44 boots before. No allocator,
pool or stack size changes. Adopted.

## #2017, #2018, #2280: an initialization fact names the value it was proved for (measured)

A rule of the compiler's initialization check; no code generation changes.
The compiler with this branch and the two next to it (#2017, #2285, #2283)
compiles the 31 kernel commands of a build to the same objects as the
compiler of issue #1749. No kernel source changes. The pool workload is not
repeated. Adopted.

## #2285, #2019, #2286, #2287: padding that becomes undefined reaches every state (measured)

A rule of the compiler's initialization check; no code generation changes.
The compiler with this branch and the two next to it (#2017, #2285, #2283)
compiles the 31 kernel commands of a build to the same objects as the
compiler of issue #1749. No kernel source changes. The pool workload is not
repeated. Adopted.

## #2283, #2342: a callee's write counts for what it covers (measured)

A rule of the compiler's initialization check; no code generation changes.
The compiler with this branch and the two next to it (#2017, #2285, #2283)
compiles the 31 kernel commands of a build to the same objects as the
compiler of issue #1749. No kernel source changes. The pool workload is not
repeated. Adopted.

## #2282: zero_fill clears padding (measured)

A type with padding is cleared by integer stores over its whole size instead
of one store per field. `scripts/space_delta.py` against issue #1749:
kernel text is 208 bytes smaller on QEMU and 192 on RPi5, in the test and in
the production image. Data, BSS, every data symbol and `usable_ram_start`
are unchanged. The compiler repairs in between (#2017, #2285, #2283) change
no kernel object. The pool workload is not repeated. Adopted.

## #2211: operators on addresses, and a smaller compile (measured)

A type rule for operators, and less allocation inside the compiler; no code
generation changes. The compiler with both compiles the 31 kernel commands
of a build to the same objects as the compiler of issue #2282. No kernel
source changes. The pool workload is not repeated. Adopted.

## #1718: a stored type fits only as it is stored (measured)

A type rule for addresses, slices and function values; no code generation
changes. The compiler with it compiles the 31 kernel commands of a build to
the same objects as the compiler of issue #2211. No kernel source changes.
The pool workload is not repeated. Adopted.

## #2299: a generic instance's definition proves nothing (measured)

Code generation reads a match payload's type from the checked instance. The
compiler with it compiles the 31 kernel commands of a build to the same
objects as the compiler of issue #1718. No kernel source changes. The pool
workload is not repeated. Adopted.

## #2023 and the checker rules of its stack: 8 to 12 bytes less text (measured)

Six branches of compiler rules (#2304, #2105, #2309, #2023, #2147, #1776 and
the issues with them) and two kernel edits for #2023: virtio_blk_submit says
`return false` where the compiler returned 0 for it, and
kernel_current_sync_fail_stop_leveled is noreturn. The edits take 8 bytes of
text from each of the two QEMU kernel objects and 12 from each of the three
RPi5 ones; data and bss are unchanged. With the same source, the compiler
rules change no object of the 31 kernel commands. The pool workload is not
repeated. Adopted.

## #2324: a shared-borrowed owner keeps its parts (measured)

A checker rule; code generation is not touched. The compiler with it compiles
the 31 kernel commands of a build to the same objects as the compiler of the
stack below it. No kernel source changes. The pool workload is not repeated.
Adopted.

## #85 the riscv32 event wait (measured)

Only `kernel/arch/riscv` and the riscv32 harness change; no file that an
arm64 image links does. riscv32: two words per hart, 32 bytes of .bss
(`event_pending`, `event_sleeping`), linked by the QEMU and SoC harnesses.
Adopted.

## #85 slice C the riscv32 lowering of interrupt_wait and interrupt_notify (reuse)

A compiler pass that acts on riscv32 only, and adds no storage there: the
calls it makes are of the functions measured above. On arm64 it returns the
program unchanged. The measurement of #85 slices A and B is reused. The name rule that joined it later only accepts
programs it refused before, and generates nothing.

## #1841 slice 22 the absent block device of riscv32 (reuse)

One new kernel source, `kernel/platform/soc_i9/block_absent.tkb`: six functions
that answer "no device", no data. No image links it yet and no file an arm64
image links changes, so the measurement of the previous review is reused.

## #1841 slice 24 the syscall layer on riscv32 (object comparison)

arm64: the copy of received bytes to the user moves from `kernel/net/tcp.tkb`
into both network drivers. In the four kernel objects `tcp_retained_rx_read`
shrinks from 388 to 380 bytes, some read-only constants change places, and
nothing else that is linked changes. No data, storage or pool changes, so the
pool measurement of the previous review is reused.

riscv32: the absent network, the absent fan and three arch files. No image
links them. The absent network's only storage is one word, whose address names
the capability.

## #1841 slice 25 the riscv32 user entry (object comparison)

arm64: the shared files change names only. In the four kernel objects every
function keeps its bytes; four functions refer to a renamed symbol, and two
constants are new. No data, storage or pool changes, so the pool measurement
of the previous review is reused.

riscv32: `user_entry.S` and `user_entry.tkb`. The harness links the assembly
(its `.bss` is the probe's two words); no image links the Takibi half yet.

## #2308 and the constant and operand rules on it (measured)

Repairs of constants, wire operands, operand width and order, and lost range
facts (#2422, #2308, #2043, #2079, #2395, #2351, #2036, #2046, #2238, #2129,
#2274, #2298, #2125, #2127). The compiler with them compiles the 31 kernel
commands of a build to the same objects as the compiler of issue #2324. No
kernel source changes. The pool workload is not repeated. Adopted.

## #2301 selection of an overload (measured)

Rules of the type checker only. The compilers before and after compile the
kernel and linux_user commands of a build to the same objects: 191 commands,
without nine fixture kernels (QEMU dma and invariant_stop, RPi5 gem_tx) that
were not compared. No kernel source changes. The pool workload is not
repeated. Adopted.

## #2288, #1754, #2336, #2416: padding of values, variants and references (object comparison)

A rule of the compiler's initialization check; no code generation changes.
The compilers before and after this change build the same objects for 173
compile commands: the four arm64 kernel roots and their probes, the riscv32
kernel and bare harnesses, and the linux_user programs. No kernel source
changes, so the pool measurement of the previous review is reused.

## #2136 step 1 the list of owners on the common IR (object comparison)

Compiler only: a list that is printed on request, one more operation of the
common IR, and the position of one error. Both trees were built with
`kernelbuild` and `linuxbuild`. All 359 objects and images are the same byte
for byte, except the RPi5 debug object, which holds the path of its tree and is
the same when both compilers run in one directory. No storage, layout or
allocation changes, so the pool measurement of the previous review is reused.

## #2308, #2185, #2301, #2288 and #2136 together (object comparison)

The five compiler branches above, reviewed as one tree on eccdbe430. The
compilers of eccdbe430 and of this tree ran the same 205 compile commands: the
kernel roots, the net-wake and 37 race-window overlays, the nine fixture
kernels, the riscv32 kernels and the linux_user programs. Exit code,
diagnostics and object are the same for 204. The other is
`linux_user/wire_endian`, which has new lines for #2351; its old source gives
one object with both compilers. No kernel source changes, so the pool
measurement of the previous review is reused.

## #2137 slice 1 `unsafe` for references and slices through a raw pointer (object comparison)

A rule of the type checker and two native programs. No kernel source changes.
The compile commands of both arm64 kernels, their test and fixture roots, the
EL0 programs, the riscv32 checks and linux_user were run with the compiler
before and after: 179 of 181 objects are byte for byte the same, and the other
two are the native programs whose source changed. The pool measurement of the
previous review is reused.

## #2227, #2209 and #2137 slice 1 together (object comparison)

Three compiler branches on the five above, reviewed as one tree. The tree
before them with its compiler and this tree with its own ran the same 205
compile commands: the kernel roots, the net-wake and 37 race-window overlays,
the nine fixture kernels, the riscv32 kernels and the linux_user programs. All
commands succeed in both. 151 objects are the same. The 53 arm64 kernel objects
differ in one way: the accessor `memory_map_pool_record_unlocked` is new (24
bytes and its unwind entry; 36 and 44 bytes in the debug objects), and the nine
functions that call it keep their instructions and name it in place of
`memory_map_pool_record`. The other object is `linux_user/slice_from_field`,
whose source changed for #2137. No data, storage or allocation changes, so the
pool measurement of the previous review is reused.

## #2272 first value of a function pointer (linked kernels)

`uart_rx_handler` (16 bytes) moves from `.bss` to `.data`, and the boot code
that wrote its first value is gone. `scripts/space_delta.py` against main:

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | -152 | -152 |
| data, `kernel.elf` | +8 | +8 |
| text, production | -152 | -120 |
| data, production | +8 | +8 |
| bss and `usable_ram_start` | 0 | 0 |

No symbol changes its size, and no pool or allocation changes, so the pool
measurement of the previous review is reused. The compiler gives the same
objects as before for the 152 arm64 kernel and linux_user compile commands on
main's sources. The later change of
the unused-function check decides only whether a program is accepted, so these
measurements stand for it too.

## #2272 on the eight compiler branches (object comparison)

The same 205 commands, again against the tree before #2227 with its compiler.
All succeed. 148 objects are the same, and four native programs have new
sources (const_global, locked_cell, pl011_rx, slice_from_field). To the change
of the 53 arm64 kernel objects above, #2272 adds only what its own review
states: `uart_rx_handler` moves from `.bss` to `.data`, `uart_init` loses one
call, the boot reset and its cell store are gone, and `uart_rx_initial` (8
bytes) is new. The linked figures of that review and the pool measurement are
reused.

## The compiler branches with #2281, #2343 and #2048 on them (object comparison)

One tree on 6a3ec4c32, which already has #2308. That commit and this tree, each
with its own compiler, ran the same 205 compile commands; all succeed. 146
objects are the same, the four riscv32 kernel objects among them. Six native
programs have new sources (align_ptr_proof, const_global, locked_cell, mem,
pl011_rx, slice_from_field). The 53 arm64 kernel objects differ by what the
sections above state for #2227 and #2272, and by #2048: one `dmb ishst` each in
`crash_snapshot_publish` and `diagnostic_trace_record`. With the alignment
around it, a kernel object without debug code grows by 4 bytes of text on QEMU
and by 16 on RPi5. The same sources compiled without and with the last three
changes differ in those two functions only. No data, storage or allocation
changes beyond #2272's, so the pool measurement of the previous review is
reused.

## #1986, #2007, #2418, #2419 duplicated sockets, execveat, atomic region claims (linked images)

Against eccdbe430, `scripts/space_delta.py`: test text grows by 1536 bytes on
QEMU and 872 on the RPi5, production text by 1344 and 680. Initialized data,
BSS and `usable_ram_start` are the same in every image. Each claimed array's
flag grows from 1 to 8 bytes (10 on QEMU, 21 on the RPi5); the growth stays in
the padding of the same BSS span. No new allocation class: a duplicated socket
takes a descriptor slot, as a duplicated file does. The boot's exec-at check
raises the peak of descriptor blocks past one chunk, so the pool keeps one
empty chunk at the end, which the page balance now counts; the disk image keeps
136 free blocks. riscv32: three trap counters become atomic words. Adopted.

## #1768 an exit never hands over to a kernel sleeper (linked images)

Against the stack of #1986: test text shrinks by 2536 bytes on QEMU and 1160
on the RPi5, production text by 2496 and 1136, since the exit's case for a
sleeper in the kernel is gone. No data or BSS symbol changes size, and
`usable_ram_start` is the same; the RPi5 test image's BSS starts one page
earlier. No allocation changes. On the RPi5, five runs each: fork +0.05 %,
pipe +0.8 % throughput, hackbench +0.8 % time, all inside the spread. The time
from a waker's write and exit to its sleeper's return on the same CPU goes
from 127.7 to 128.4 us (300 rounds in each of two boots). Adopted.

## #2138 debugger words, ASID words and published records (linked images)

Against the branch of #1768, by comparing the linked images: test text grows
by 96 bytes on QEMU and 128 on the RPi5, production text by 96 and 64. The
growth is boot code: the ASID words are set by one small function each, and
the readers of those words keep their instructions. Eight debugger words grow
from 1 to 8 bytes in BSS (six of them in a production image); the size of the
BSS span and `usable_ram_start` are the same in every image. No allocation
changes. Adopted.

## #1768, #2138, #2106, #2047, #2484, #2492 and #2490 on the compiler branches (linked images and object comparison)

One tree on the compiler branches above, against those branches (linked images,
`llvm-size`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | -152 | +1136 |
| text, production | -304 | +912 |
| data, bss and `usable_ram_start` | 0 | 0 |

The three sections above say what the first branches add. New here: the
virtqueue reads its used ring in two copies (640 bytes in two functions, 180
less in a third, on QEMU), the RPi5 event ring poll looks at the Cycle bit
first (296 bytes in two functions), and `virtio_blk_store` grows from 8 to 12
bytes for the next avail index. `test_reverted_control` keeps its 8 bytes of
data. No allocation class, pool or lifetime changes beyond the first section's,
so its measurement is reused.

The 205 compile commands were run three times: the compiler branches, the same
sources with this tree's compiler (the two boot claims renamed to
`region_of_unlocked`), and this tree. The compiler alone changes only the claim
functions of the regions and their flags, and the two boot functions that name
them. The sources change functions of the files that the branches edit, the
callers that use `virtio_blk_store` or have a changed function inlined, and
nothing else. Adopted.

## #2138 slices 5 and 6 (linked images)

Against 5489b005c, with `scripts/space_delta.py`: text, data, BSS and
`usable_ram_start` are the same in the test and production images of QEMU and
the RPi5, no symbol changes size, and both production images are
byte-identical. The riscv32 kernel was not measured: its boot tables keep their
element count and size, and an entry is now an atomic word. Adopted.

## #2136 `kernel_stop` and the proof that a place is empty (object comparison)

On the sources before both changes, the compiler before and after them gives
the same object for every one of 204 compile commands (the slides program of
the board is one of them). With the new sources and the new compiler, the arm64
kernel objects, the native programs and the riscv32 kernel for QEMU are the
same again; the two debug objects differ, and they contain the
path of their tree. Three test mains of the riscv32 board differ on purpose:
they stop in a function of their own when there is no console, and attach the
framebuffer after that check. Their text grows by 56, 56 and 64 bytes, with no
data or bss. The pool measurement of the previous review is reused.

## #2136 the ownership rules on the common IR (object comparison)

Only verdicts of the compiler change. The compiler before (c22befeba) and after
the change gives the same object for every one of 204 compile commands on the
same sources: both arm64 kernels, the native programs, the riscv32 kernels for
QEMU and for the board. One test source changes: the bare riscv32 framebuffer
test attaches the device after its console check, and its text grows by 4
bytes. No data, storage or allocation changes, so the pool measurement of the
previous review is reused.

## #2136, #2135, #2138 and #2476 on one tree (linked images)

The ownership rules on the common IR, joined with the kernel branches above,
change no image: against 6ea2073e3 the loaded bytes of the test and production
images of QEMU and the RPi5 are identical. The same comparison after #2476:
both production images keep their sizes and every symbol its size. The test
images grow by 264 bytes of text on QEMU and 256 on the RPi5, for the race
probe that reaches its chain through a `LockedCell`; its lock moves from a
global of 8 bytes into the cell. `usable_ram_start` is the same in every image.
No allocation class, pool or lifetime changes, so the pool measurement of the
previous review is reused. The compiler allocates 1006.8 M words for the QEMU
kernel, 97 % of its budget: 898.9 M before the join, the rest is the common IR
that every compile builds. Adopted.

## #2135 a lock in the same struct (object comparison)

Verdicts of the compiler and one new declaration that no kernel source uses
yet. The kernel objects of QEMU and of the RPi5 are byte-identical to those of
the tree before the change, so no image, storage class, pool or lifetime
changes, and the pool measurement of the previous review is reused. The
compiler allocates 1006.98 M words for the QEMU kernel, 0.02 % more, and
1107.4 M for the RPi5.

## #2493: the declared read order of device snapshots (linked images)

Against `5489b005c` (linked images, `scripts/space_delta.py`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | -392 | -704 |
| text, production | -392 | -704 |
| data, bss and `usable_ram_start` | 0 | 0 |

No data, BSS or read-only symbol changes its size. In the production images the
used-ring snapshot shrinks from four functions of 1132 bytes to two of 820 on
QEMU (1140 to 816 on the RPi5). On the RPi5 the xHCI event poll shrinks from
888 bytes in seven functions to 588 in two, and each GEM descriptor peek grows
from 216 to 280 bytes for its second refresh. No record, pool or lifetime
changes, so there is nothing to measure at run time. An empty poll loads one
field instead of an element. A found GEM descriptor costs one more invalidate;
that cost was not timed. Adopted.

## #2485: a wider RISC-V publish fence (linked images)

One fence of the RISC-V lowering names more accesses: `fence ow, ow` for
`fence w, ow`, four bytes as before. No riscv32 image has a DMA driver, so none
contains it. The linked QEMU and RPi5 kernels are byte-identical to those of
`b615412b7`, whose measurement stands. Adopted.

## #2493 and #2485 joined with the ownership rules (linked images)

The join of the two branches above against `b06020d0f`, the branch with the
ownership rules on the common IR. Text falls by 384 bytes in the QEMU test
image and 392 in the production image, and by 712 and 704 on the RPi5: the
change of #2493, within alignment. Data, BSS, `usable_ram_start` and the size
of every data symbol stay. The changes of the race windows are in test
overlays only. No record, pool or lifetime changes, so the pool measurement of
the previous review is reused. The compiler allocates 1006.7 M words for the
QEMU kernel, 97 % of its budget, and 1106.9 M for the RPi5. Adopted.

## #536, #2165 and #2368: block groups, stat times and random bytes (linked images)

Pull requests #2505, #2506 and #2507 joined, against `8997e99bc` (linked
images, `scripts/space_delta.py`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +9976 | +14752 |
| text, production | +9328 | +13952 |
| data | +48 | +48 |
| bss, `kernel.elf` | 0 | -16384 |
| `usable_ram_start` | 0 | 0 |

The ext2 mutation state grows by 600 bytes for one more undo row and for the
release that spans several block groups. Four random key words take 64 bytes,
and the request count and the clock base 8 each. On the RPi5 4731 bytes of the
text are the USB provisioning image that the kernel carries. The fall of the
RPi5 bss is alignment padding before a segment, not a smaller object. No page
pool or record changes its size, and none of the new state is per process, so
the pool measurement of the previous review is reused. The text pays for
volumes over 8 MiB, real file times and getrandom. Adopted.

## #2371, #2080 and #2367: a private copy of a file in memory (linked images)

Pull requests #2532, #2533 and #2534 joined, against `808e9e595` (linked
images, `scripts/space_delta.py`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +2320 | -824 |
| text, production | +2192 | -1000 |
| data | 0 | 0 |
| bss | 0 | 0 |
| `usable_ram_start` | 0 | 0 |

On the RPi5 the USB provisioning image that the kernel carries is 3216 bytes
smaller, because the user payload goes into it without its symbols; without
that the text grows as on QEMU.

The record of an address space's mappings changes class. It grows from 512 to
4096 bytes, because the region has 16384 pages in place of 4096 and each page
has two bits. The boot log shows a pool of 16 KiB chunks with three records
each: a process that calls `mmap` costs 4096 bytes, and the first one in a
chunk takes 16 KiB. Before, a 4 KiB chunk held several records. A process that
never maps memory has no record, and the last use gives the chunk back except
the one that a pool keeps. The other pools do not change.

A file mapping takes one page of its own for each page of the file, touched or
not, and two processes that map one file hold it twice. A page cache (#1406)
removes that; records for ranges in place of bits (#2370) remove the 4 KiB.
Adopted for CPython until then.

## #2510 cheaper passes and a new error of the compiler (object comparison)

Passes of the compiler that allocate less, and one new error. No kernel source
changes. The kernel objects of QEMU and of the RPi5 are byte-identical to those
of the tree before the change, so no image, storage class, pool or lifetime
changes, and the pool measurement of the previous review is reused. The
compiler allocates 878.1 M words for the QEMU kernel, 1006.55 M before, and
968.3 M for the RPi5, 1106.9 M before. The full borrow analysis, which every
compile runs now, is 141 M of the QEMU number.

## #2136 the rules for guards on the common IR (object comparison)

Only verdicts of the compiler change, and no kernel source. The compiler before
(edf3bd0ef) and after the change gives the same object for every one of 164
compile commands: both arm64 kernels with their production, debug and fixture
images, the native programs and three riscv32 kernels. No image, storage class,
pool or lifetime changes, so the pool measurement of the previous review is
reused. The compiler allocates 896.1 M words for the QEMU kernel, 878.4 M
before, and 991.7 M for the RPi5, 968.7 M before. Of the QEMU difference 5 M is
the verdict and the rest the table of held guards that the kernel build asks
for. Adopted.

## #1748 the rules for values derived from an owner on the common IR (object comparison)

Only verdicts of the compiler change, and no kernel source. The compiler before
(bf430f39b) and after the change gives the same object for every one of 160
objects of 164 compile commands: both arm64 kernels with their production,
debug and fixture images, the native programs and three riscv32 kernels. No
image, storage class, pool or lifetime changes, so the pool measurement of the
previous review is reused. The compiler allocates 888.5 M words for the QEMU
kernel, 895.8 M before, and 984.0 M for the RPi5, 991.3 M before: the longer
list costs 9 M and the older walk that went cost 16 M. Adopted.

## stack-kernel-5: borrows that outlive their place (object comparison)

Only verdicts of the compiler change, and no kernel source. The compiler before
(60745aba9) and after the change gives the same object for every one of 167
compile commands: both arm64 kernels with their production, debug and fixture
images, the native programs and the riscv32 kernels. No image, storage class,
pool or lifetime changes, so the pool measurement of the previous review is
reused. The compiler allocates 885.0 M words for the QEMU kernel, 888.5 M
before, and 979.7 M for the RPi5. Adopted.

## Issue 2235 group: written places, copies, enums and private names (object comparison)

Verdicts of the compiler, and one kernel source change: the vector table joins
module arch, because it names a private handler of that module. main.o of the
QEMU kernel and of the RPi5 is byte-identical to that of 6f35eae76, so no image,
storage class, pool or lifetime changes, and the pool measurement of the
previous review is reused. The compiler allocates 888.2 M words for the QEMU
kernel, 885.1 M before, and 983.3 M for the RPi5, 979.8 M before. Adopted.

## Issue 945 group: fresh pool slots, padding and the end of storage (object comparison)

Verdicts of the compiler, and two kernel sites that now zero a slot before it
goes to its pool: contention_hold and pin_sharing_setup, both evidence code. No
storage class, pool or lifetime changes, so the pool measurement of the previous
review is reused. Text of main.o grows by 168 bytes on QEMU and 192 on the RPi5;
the linked production images hold neither function and keep every function's
size (.eh_frame differs by 4 bytes). The native programs are byte-identical but the three that got the same line. The
compiler allocates 898.5 M words for the QEMU kernel, 888.2 M before, and
994.2 M for the RPi5, 983.2 M before. Adopted.

## #2151, #2212 and #2026 (linked images)

The privilege checks, the profiler's throttle and the ASID commit in one hold,
against `d86c91575`.

| | QEMU | RPi5 |
| --- | --- | --- |
| text, `kernel.elf` | +1760 | +2992 |
| text, production | +1728 | +2992 |
| data and `usable_ram_start` | 0 | 0 |
| bss | 0 | -8192, -4096 in production: alignment |

Of the RPi5's text 1326 bytes are the larger EL0 probe in the provisioning
container. One symbol grows: `profile_core_state`, 256 to 288 bytes, by a
counter for each core. The six ids of a process moved from one part of its
record to another; no record, pool or lifetime was added, so the pool
measurement of an earlier review is reused. Adopted.

## #2154 and #2513: queues for the scheduler and the tick (linked images)

Ring queues for the Ready processes, timer wheels for the waits a deadline
ends and for ITIMER_REAL, against `3017e8cce`.

| | QEMU | RPi5 |
| --- | --- | --- |
| text, `kernel.elf` | +3380 | +3556 |
| text, production | +2084 | +2212 |
| data | +8 | +8 |
| bss, `kernel.elf` | +4096 | +4096 |
| `usable_ram_start` | 0 | 0 |

One store is new, `process_queues`, 2808 bytes: 340 queue heads, a mask and a
position for each of five wheels, and the count that orders the Ready ones.
`tick_wake_store` shrinks by 32 bytes and `kernel_idle_starvation` grows by 32.
A `ProcessRecord` grows by 40 bytes to 2824: two pairs of links with the queue
they are in, and its place in the Ready order. A 16 KiB chunk holds five
records as before, so no process costs a page more. No pool, no lifetime and
no allocation is added: a queue is made of links in records that exist, and a
record leaves its queues before it leaves the pool. Adopted.

## stack-kernel-6: the kernel line on the compiler line, and slices of io storage (object comparison)

The join has the kernel sources of #2151, #2212, #2026, #2154 and #2513 and
the compiler and the two zeroed evidence slots of the Issue 945 group. Their
reviews above were measured on either line and are reused: the changes touch
different functions, and the test-only text on the joined tree is the sum of
both (955 symbols and 172316 bytes on QEMU, 953 and 171816 on the RPi5). The
repairs of #2522 and #2499 are verdicts of the compiler: main.o of the QEMU
kernel and of the RPi5 is byte-identical with the compiler before and after
them. The compiler allocates 903.5 M words for the QEMU kernel, 903.4 M before
the repairs, and 999.3 M for the RPi5, 999.2 M before. Adopted.

## #1738 and #1737: an ASID rollover without a world stop (linked images)

Each core's running number and the numbers kept back, against `b6f4e48af`.

| | QEMU | RPi5 |
| --- | --- | --- |
| text, `kernel.elf` | -3408 | -3376 |
| text, production | -2972 | -3012 |
| data | -48 | -48 |
| bss, `kernel.elf` | 0 | 0 |
| bss, production | 0 | +4096: alignment |
| `usable_ram_start`, `kernel.elf` | 0 | 0 |
| `usable_ram_start`, production | -32768 | 0 |

`asid_cell` grows by 64 bytes, to 96: two words for each of four cores. An
install copies the 88-byte state on the kernel stack in place of 24. The retry
loops, the back-off, five counters and two injection words are gone. No pool, no
lifetime and no allocation is added. A rollover keeps at most four of 65,534
numbers from use for a generation. Adopted.

## #2263, #1761, #2229 and #1426: counted readers and atomic pool words (linked images)

Against `8cacb03ed`.

| | QEMU | RPi5 |
| --- | --- | --- |
| text, `kernel.elf` | +956 | +1100 |
| text, production | -4 | +244 |
| data | 0 | 0 |
| bss | 0 | 0 |

No storage, pool or lifetime is added. The test kernels grow by two boot checks
(`scripts/test_production_delta.tsv`). A pool operation has an acquire load for
each slot word it looks at, where it had a plain one. Adopted.

## stack-kernel-7: the compiler and kernel lines on main with block groups and getrandom (linked images)

The whole join against `a713598cf` (linked images, `scripts/space_delta.py`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +2856 | +5720 |
| text, production | +840 | +3632 |
| data | -40 | -40 |
| bss, `kernel.elf` | +4096 | -4096 |
| bss, production | +4096 | 0 |
| `usable_ram_start`, `kernel.elf` | +32768 | 0 |

The storage is that of the reviews above: `process_queues` with 2808 bytes,
`asid_cell` larger by 64, the retry counters of the rollover gone. No symbol is
new to the join itself. A `ProcessRecord` is 40 bytes larger, and a chunk still
holds five. On the RPi5, 2581 bytes of the text are the USB provisioning image.
The bss moves by whole pages of alignment, and the end of the QEMU test image
crosses one 32 KiB step. The fixture disk keeps its 8 MiB: `/pad` gives 8 blocks
to the test programs. Adopted.

## Pull requests #2543 to #2547: user range checks, clear loops, FIONREAD and pselect6 (linked images)

Against `87c8df5ed` (`scripts/space_delta.py`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +4356 | +1716 |
| text, production | +4188 | +1508 |
| data, bss, `usable_ram_start` | 0 | 0 |

On the RPi5 the USB provisioning image is 2713 bytes smaller, so its code grows
by about as much as QEMU's. No data symbol, pool or lifetime is new. A user
write range holds one more word, the branch table that its check looked up. A
pselect6 has three sets of 128 bytes on the stack of its scan, and a fourth
when its timeout expires. Adopted.

## Pull requests #2548 and #2552 to #2558: the block store, exec's environment and file calls (linked images)

Against `5f3b35b3b` (`scripts/space_delta.py`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +11888 | +21948 |
| text, production | +11444 | +21900 |
| data | +16 | +16 |
| bss, `kernel.elf` | +17039360 | +17285120 |
| `usable_ram_start` | +0x1040000 | +0x1080000 |

Nearly all of it is `block_store`, 17039368 bytes: 16 MiB of whole disk blocks
and 256 KiB of names and use times. It is static, so the page allocator has
16.25 MiB less on QEMU and 16.5 MiB less on the RPi5 from boot on, whether a
program reads files or not. That is 1/64 of the memory QEMU gives the kernel.
For it the second start of CPython's REPL makes 2740 device reads and not 19820
(the pull request's numbers, not measured again here). The page cache of #2369
takes its place. riscv32 keeps nothing in it, but its one set of eight blocks
is still linked there.

`file_lock_cell` is 3088 bytes, 64 record locks for the whole system. On the
RPi5, 10198 bytes of the text are the USB provisioning image. An exec's
environment uses the page that the exec already owns; the new image's first
stack page has room for 3456 bytes of strings and vectors, and what a program
does not use goes back to its stack. Adopted, as a stopgap.

## #1841 slice 26 the first image with the process core (measured)

arm64: the RegionPool step is written as the size of a usize (#2420) and the
four kernel objects are byte-identical, so the pool measurement of the
previous review is reused.

riscv32, the test image of 8 MiB on QEMU: 865 KB of text, 24 KB of constants,
201 KB of unwind tables, 727 KB of BSS and 393 KB of boot, interrupt and
overflow stacks. 990 pages are left for the allocator. A process with nothing
mapped takes about 8.6 pages, 7 of them its kernel stack: 113 fit.

## #1844 and #1628 slices 27 and 28 traps, idle and slides on riscv32 (object comparison)

arm64: the compiler changes (the RegionPool step, the riscv32 trap entry)
leave the four kernel objects byte-identical. `kernel/boot/fdt.tkb` gains one
function that no arm64 image calls; `--gc-sections` drops its 172 bytes. The
pool measurement of the previous review is reused.

riscv32, the slide image of the FPGA board: 1,565,896 bytes in flash, 460 KB
of them the three test slides. Pages start at 0x80298000, which leaves
5.4 MiB of the 8 MiB for the allocator.

## #1563 slice 29 ELF32 images and the first riscv32 program (object comparison)

arm64: the load plan reads both ELF classes through one record, and PID 1's
start is split between two files. Only the ELF readers, execve's commit and
PID 1's start change code. Linked text grows by 532 bytes on QEMU and by 588
(production) and 652 on the RPi5; data and BSS keep their sizes. No storage,
pool or allocation changes, so the pool measurement of the previous review is
reused.

riscv32: the program is 9 KB in the kernel image. Mapped, it takes 3 pages of
its file, 128 of heap that are allocated at the start as on arm64, one stack
page and what its stack touches.

## #1563 slice 30 /dev/fb0 on riscv32 (object comparison)

arm64 has no framebuffer: the descriptor kind has its arms in the system
calls, everything behind `framebuffer_present` folds away, and /dev/null and
/dev/zero now open through one function. Linked text falls by 296 bytes
(312 production) on QEMU and by 232 (248 production) on the RPi5; data and BSS
keep their sizes. No storage, pool or allocation changes there, so the pool
measurement of the previous review is reused.

riscv32: a mapping of the framebuffer takes leaf entries and no page of the
allocator's but the leaf tables they need. The test image holds a framebuffer
made of memory, 39 pages (156 KiB) that the allocator does not get.

## #1628 slice 31 /dev/fb0 on the takibi-hardware SoC (linked image comparison)

arm64: the boot line comes from a function of the architecture. Against
slice 30 the linked text changes by -4 bytes on QEMU and +4 on the RPi5, the
debug images by 0; data and BSS keep their sizes. No storage, pool or
allocation changes, so the pool measurement of the previous review is reused.

riscv32: the SoC image maps the hardware's framebuffer window, so no page of
RAM holds pixels there. A hart without ASID bits flushes its TLB on every
address space switch; it stores nothing for it.

## #2420, #1841, #1844, #1563 and #1628 the riscv32 core on the kernel branches (linked images)

The five sections above as one tree on the ProcessRecord slices, against those
(linked images, `llvm-size`):

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +232 | +328 |
| text, production | +216 | +280 |
| data and `usable_ram_start` | 0 | 0 |

No data, BSS or read-only symbol changes size; the BSS of the RPi5 test image
starts one page later. By symbol the text is what the sections name: the ELF
plan for two classes, PID 1's start in two files, and one open for the devices.
No storage, pool or allocation changes on arm64, so the measurements of the
sections before are reused.

riscv32, the test image of 8 MiB on QEMU: 845 KB of text, 34 KB of constants,
208 KB of unwind tables, 727 KB of BSS, 393 KB of stacks and the 156 KiB
framebuffer. 951 pages are left for the allocator, 8 more than before the
rebase, and 109 processes fit, one more. After each reset every page and stack
slot is back. Adopted.

## #2495 riscv32 programs at fixed addresses (linked images)

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | -68 | -60 |
| text, production | -68 | -60 |
| data and BSS | 0 | 0 |

arm64: six functions of the ELF loader change size; the largest change is
`distro_elf_validate_with_length`, 68 bytes less on QEMU. No storage, pool or
allocation changes, so the measurements of the sections before are reused.

riscv32: the kernel's text grows by 1740 bytes, for the base of a file at fixed
addresses and the search for the program header table; constants and unwind
tables change by 12 bytes in sum. 951 pages for the allocator and 109 processes
in 8 MiB are as before, and every page and stack slot comes back. The first
program's own text and constants are 3526 bytes instead of 3881, although it
does one check more: its strings and data need no functions that return their
addresses. Its 12 KiB of pages stay.

## #1628 the slide viewer in U (linked images)

arm64: the four linked kernels (`kernel.elf` and `kernel-production.elf` for QEMU
and RPi5) are byte for byte those of the previous review, compared with `cmp`.

riscv32: the first image of `riscv32-core-qemu` keeps its 951 pages and 109
processes. The viewer is a second image. Its ELF file has 475616 bytes, of which
three slides are 461024, and maps 117 pages; the file also lies in the kernel's
image, which leaves 839 pages for the allocator. So a slide costs 153664 bytes
twice. Each process also gets 128 pages of heap at its start. Run on QEMU in 8
MiB, 10 slides start and 11 are refused for lack of memory. For the
takibi-hardware SoC a calculation from the linked image, which agrees with both
QEMU runs, gives 17; it was not run. With one copy the link script and the flash
slot would each allow 33, also calculated. Accepted for this slice; another
source for the slides is a decision of its own (#1628).

## #2501 guard pages below the riscv32 static stacks (linked images)

arm64: no function, data, BSS or read-only symbol changes size, and
`usable_ram_start` does not move. The rule for a guard page moved to a file that
both architectures use; on RPi5 the text section is 32 bytes shorter, which is
padding.

riscv32: the guards cost no RAM. Each of the 12 runs in the stack block, 384
KiB, already keeps its lower 16 KiB free, and the guard is the lowest page of
that. New are 4 KiB of BSS, a second leaf table for the megapage after the
text's, and about 1.5 KB of text and constants, the test's code included. On
QEMU the block spans two megapages and the second table is used; in the two SoC
images it lies in the first. The 4 KiB fall into the gap before the block's
32 KiB alignment in all four images, so `usable_ram_start` does not move there
either: 951 pages for the allocator and 109 processes in 8 MiB, as before. An
image whose gap is smaller would lose 32 KiB.

Of the 12 runs one hart uses two, the boot stack and the overflow stack. The
other ten, 320 KiB or 80 pages of the SoC's 8 MiB, are kept for harts that these
images never start and for interrupt stacks that riscv32 does not use yet. That
is as before this change; giving them back is a decision of its own. Adopted.

## #1563 more than one process and signals on riscv32 (linked images)

arm64: no data, BSS or read-only symbol changes size and `usable_ram_start` does
not move. Text grows by about 1.1 KiB in each image: waitid's code, which arm64
does not reach (#1824), the ABI's offsets, and the copy of a device leaf in a
fork. The deepest call path is the 10320 bytes that it was.

riscv32: the page that signal handlers return to is one page of the kernel's
text, mapped into every process under the leaf table that the stack has already,
so a process costs no page more. The page's two instructions leave 4088 bytes of
it unused, which is the price of showing a program nothing else of the kernel.
With the code of waitid and of the frame, the text segment is 8 KiB longer, and
that carries the stack block over its 32 KiB alignment: `usable_ram_start` moves
by 32 KiB in the slides image, whose allocator has 831 pages where it had 839.
Adopted.

## #1563 files and execve on riscv32 (linked images)

arm64: no data, BSS or read-only symbol changes size, and text grows by 100
bytes in each of the four images: rt_sigaction is a function of its own, and
openat, access and the like ask whether the root is read-only, which is false
there. The frame of the dispatcher is 32 bytes smaller in the debug kernels.

riscv32: exec.tkb is linked, which costs the core image about 10.8 KB of text and
8.2 KB of BSS, the four path and argument windows of exec. The ext2 image lies
once in the kernel's read-only data and is read through the block caches that
were there: their 256 KiB of read-ahead gain nothing over memory, and stay
because the block layer is shared.

The slides were in RAM twice, in the kernel's image and in the viewer's pages,
and are there once now. On the SoC 32 slides fit in the image and its flash
slot, where 17 was the number by calculation before; the linker refuses 33. On
QEMU it stays at 10, where its loader puts the device tree. The image of 32
slides was linked and not run. Adopted.

## #2514 the riscv32 preempt words of the static stacks (reused evidence)

arm64: no source of the four linked kernels changes. riscv32: `entry.S` grows by
nine instructions; no data, BSS, stack or allocation changes, and the core image
on QEMU keeps its 943 allocator pages and 108 processes. The measurements of the
section before are reused.

## #2517 word loops for slice_copy and zero_fill (linked riscv32 images)

arm64: code generation is unchanged there, so the four linked kernels stay as
they are. riscv32: a copy of bytes takes about 120 bytes of text more at each of
its places. The text of the core image grows by 6916 bytes and that of the
slides image by 7044, 0.4 percent of an image that may have 6225920 bytes in the
flash. No data, BSS or stack object changes size. The core image keeps its 943
allocator pages; in the slides image the longer text carries the stack block
over its 32 KiB alignment again, and the allocator has 791 pages where it had
799. One shared routine would be smaller and was not chosen: it costs a call for
the many short copies and a symbol that the call graph and stack checks would
have to know. For that, boot and five slides take 61.0 million instructions on
QEMU where they took 90.1. Adopted.

## #2155, #2201, #2206 and #2511 on riscv32 (linked images)

arm64: text grows by 80 bytes in the QEMU kernel and by 144 in the RPi5 kernel,
from fdt.tkb and setitimer; no data or BSS object is added, and the RPi5 BSS is
4096 bytes smaller by where its padding falls. riscv32: u64 arithmetic in setitimer and fdt.tkb, and constants
that the ConstantHoisting pass no longer shares, take 1732 bytes of text more in
the core image and in the slides image (measured on the linked files). BSS and
data keep their size. The timer interval in a process record is 8 bytes for 4;
the pool still puts 7 records in a chunk of 4 pages, and the core image keeps its
943 allocator pages and 108 processes. The stack offset in tp (#2511) replaces a shift in the overflow path.
Adopted.

## #2160, the alignment of packed fields (linked images)

arm64: no function of the QEMU and RPi5 kernels changes. riscv32: 11 functions
that build or read network headers, which are packed and start at any address,
take bytes for a word; the core image and the slides image are 92 bytes of text
smaller, because loading bytes in wire order also saves the swap. No data or BSS
changes. Adopted.

## #2531, #2530 and #2537: user words, dup, iovec fields (linked images)

arm64: the functions take 88 bytes of text more in all, a new one for dup and
F_DUPFD against 136 bytes less in the dispatcher; the text of the linked files
grows by 112 bytes (QEMU) and 320 (RPi5) with its padding. riscv32: 48 bytes of
kernel text more. The core image also grows by 4112 bytes of read-only data,
which is its larger embedded test program. No data or BSS changes. Adopted.

## The join of the riscv32 line with main (linked images)

Measured against b4ae88652 (arm64) and against the line before the join
(riscv32). arm64: 1280 bytes of text more on QEMU and 1312 on the RPi5; data
and BSS keep their size. riscv32: the core image and the slides image each grow
by 22548 bytes of text and read-only data and 2000 bytes of BSS. That is what
main brought: private file mappings, getrandom, ext2 with several block groups,
the timer wheels. No page pool, allocation class or lifetime is added by the
join itself. Adopted.

## #2521, a file's read keeps the inode and a pointer block (linked images)

arm64: ext2_file_maps is 4992 bytes of BSS, 1248 for each of the four ext2
slots: the inode, its 14 block names, one pointer block of 1024 bytes and three
stamps. Text grows by 2812 bytes (QEMU) and 2772 (RPi5). The maps are fixed
storage beside the slots' scratch buffers; no page pool, allocation class,
lifetime or large stack frame is added. For it, a sequential read of BusyBox
(1116408 bytes) copies 1102 blocks for 6268. Extents would be smaller for most
files and have no bound for a fragmented one. Adopted.

## The riscv32 line on main 5f3b35b3b (linked images)

The whole line against 5f3b35b3b (arm64), and the joined line against the line
before this join (riscv32). arm64: text grows by 4512 bytes in the QEMU kernel
and 4792 in the RPi5 kernel, 4544 and 4808 in the production images; data by 8
bytes. BSS grows by ext2_file_maps, 4992 bytes (#2521), no other object, and the
allocator starts at the same address. riscv32, the images of the core lane: the
kernel image grows by 9532 bytes of text and read-only data and the slides image
by 12728, 4096 of them its larger embedded program; BSS keeps its size, and the
stacks and the framebuffer their addresses, so the allocator keeps its pages.
That is pselect6, FIONREAD, the walk of a user range and the checks by page,
which main brought. The deepest path of the RPi5 debug kernel is 10208 bytes,
which is all of its budget. Adopted.

## The riscv32 line on main f5e480966 (linked images)

The whole line against f5e480966 (arm64, `scripts/space_delta.py`), and the
joined line against the line before this join (riscv32). arm64: text grows by
4800 bytes in the QEMU kernel and 4968 in the RPi5 kernel, 4800 and 4952 in the
production images; data by 8 bytes. ext2_file_maps (4992 bytes, #2521) is the
only new object in BSS; with page alignment it moves the first allocator page
of the QEMU kernel up by 8 pages, and that of the RPi5 kernel not at all.
riscv32, the images of the core lane: 16860 bytes of text and read-only data
and 9856 bytes of BSS more in the kernel image and in the slides image. Of the
BSS, 8296 are the one set of block_store that main keeps there, and 1544 are
file_lock_cell. Main brought all of it. The deepest path of the RPi5 debug
kernel is 10160 bytes of a budget of 10208. The join adds no page pool,
allocation class or lifetime. Adopted.

## Issue 2525: io behind a pointer, and exact constants (object comparison)

The change is in the compiler, SPEC.md and tests. main.o and main-production.o
of both kernels, and every object of linux_user, are byte-identical with the
compiler before and after it, so the review above is reused; the RPi5 debug
object differs in the path of the worktree only. The compiler allocates
909.5 M words for the QEMU kernel, 903.6 M before. Adopted.

## Issue 2104: owners in memory, lent arrays, protected casts (object comparison)

The change is in the compiler, SPEC.md and tests, and one parameter of
`ext2_lookup_root` is a `borrow` now. Every object of both kernels, main.o
among them, and all 128 objects of linux_user are byte-identical with the
compiler and the sources before it, so the review above is reused. The compiler
allocates 910.7 M words for the QEMU kernel, 909.4 M before, and 1007.4 M for
the RPi5, 1006.0 M before. Adopted.

## Issue 2509: a guard type names its lock (object and image comparison)

The change is in the compiler, SPEC.md, tests and kernel/lib/locked_cell.tkb.
main.o and main-production.o of both kernels gain one function of 16 bytes,
`locked_cell_end_unlocked`, which every caller inlines and the linker drops.
In the linked release kernels the size of text, data and bss is the same;
`.eh_frame` differs by 4 bytes, which moves `.got` and `.data` by 8 bytes in
some images, and only those addresses in the code change. The debug kernels grow by 160
bytes of text: the boot and reporter copies make and end a guard there. The
eight objects of linux_user with a locked cell gain the same function, 6
bytes; the others are byte-identical. No storage, pool or lifetime is added,
so the review above is reused. The compiler allocates 910.9 M words for the
QEMU kernel, 910.7 M before. Adopted.

## stack-kernel-8: #2525, #2104 and #2509 on the kernel with the counted ASID state (linked images)

Against stack-kernel-7, `1e7a6a646`; the compiler and the locked cell are the
only sources of the three branches that reach an object.

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +100 | +92 |
| text, production | +92 | +100 |
| text, debug | +344 | +344 |
| data, bss and `usable_ram_start` | 0 | 0 |

In each changed object the only sections that differ are functions of
`locked_cell.tkb` and `.eh_frame`. The review of #2509 found no change of text in
a release kernel. Here `AsidState` has 88 bytes in place of 24, so
`locked_cell_load_boot` and `locked_cell_load_reporter` copy it through the
stack, because the guard ends between the load and the return: 96 more bytes of
code and 96 of stack, at boot and in a report only. No storage, pool or lifetime
is added. Adopted.

## Issues #2494 and #1171: a type for each bus's DMA addresses (compiled objects)

The kernel objects against those of 1e7a6a646 (`llvm-size`, before linking):

| | QEMU | RPi5 |
|---|---:|---:|
| text | +752 | +1560 |
| data and bss | 0 | 0 |

Each new type is one integer in a struct: no table, descriptor or register
block changes its size. The virtio and GEM descriptor writes compile to the
same instructions as before. The text is mostly the out-of-line copies of small
inline functions, which the link may drop; the setup functions of the virtio
queues grow by 32 and 40 bytes. Nothing is allocated. Adopted.

## Issue #2158, step 1: a write through a raw pointer needs `unsafe` (compiled objects)

The kernel objects against those of the base, 0dcf863bf (`llvm-size` and the
disassembly, before linking): every QEMU and RPi5 production object has the same
size and the same instructions, except two line-number constants in the RPi5
user payload. The RPi5 debug object, built without optimization, loses 88 bytes
of text where a pointer variable was folded into its one use. No data, table or
allocation changes. Adopted.

## Issue 2138: root 0's record in a file of its own (linked images)

Against `4f72e6828`. Two functions are new, `boot_root_activate` (104 bytes) and
`boot_root_backing` (36 bytes), which each release caller inlines;
`address_space_initialize_boot_root` loses 56 bytes.

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +92 | +68 |
| text, production | +100 | +124 |
| text, debug | +208 | not measured |
| data, bss and `usable_ram_start` | 0 | 0 |

In the release objects two more functions differ, `address_space_backing_read_checked`
and `address_space_diagnostic_snapshot`: the same instructions with other
registers and the same size. So no path but the boot does more work. No storage,
pool or lifetime is added. Adopted.

## stack-kernel-9: the DMA address types, #2158 and #2138 with main (linked images)

`scripts/space_delta.py` against `b4ae88652`. The join holds the three compiler
branches of stack-kernel-8, #2494 with #1171, step 1 of #2158, and #2138.

| | QEMU | RPi5 |
|---|---:|---:|
| text, `kernel.elf` | +388 | +360 |
| text, production | +396 | +416 |
| loaded bytes, production | +112 | +96 |
| data, bss and `usable_ram_start` | 0 | 0 |

No data, bss or read-only symbol changes its size. The parts are those of the
sections above: the two copies of `AsidState`, the setup functions of the DMA
queues and root 0's record. The marks of #2158 add nothing. No storage, pool or
lifetime is added. Adopted.

## 2026-12-25: errors for wrong programs (#2529, #2461)

The compiler refuses more programs, and holds match arms and enum values
exactly. No kernel source changes. `main.o` and the linked development and
production images of QEMU and RPi5 are byte for byte those of the base,
a00ad4b11. No storage, allocation class or lifetime changes.

## 2026-12-25: the compiler tests and the global protection rule (#2138)

One comment of `bin/main.ml` changes, and no kernel source. `main.o`,
`kernel.elf` and `kernel-production.elf` of QEMU and RPi5 are byte for byte
those of the base, dcc1008f4. No storage, allocation class or lifetime changes.

## Issue #2182: a per-CPU buffer is used through a claim (compiled objects)

The kernel objects against those of the base, c8935c008 (`llvm-size` and the
disassembly by function, before linking):

| | QEMU | RPi5 |
|---|---:|---:|
| text | +301 | +297 |
| data | 0 | 0 |
| bss | +64 | +64 |

The bss is one claim word for each CPU's trace copy and probe copy; the crash
reader's word was there before. Only the crash snapshot and console functions,
three boot probes and the instances of `claim_cell_*` change. The context
switch, the syscall entry and exit and the timer interrupt have the same
instructions. Test-only text falls by 8 bytes on QEMU and 40 on RPi5 against
its ceilings. Nothing is allocated. Adopted.

Joined onto stack-kernel-9 (`a00ad4b11`), linked images: text +264 QEMU and +280
RPi5, production +216 and +268; data, bss and `usable_ram_start` 0, because the
64 bytes of bss fall into padding.

## Issue #1937: an nmi root reaches no lock class (compiled objects)

The four kernel objects (QEMU and RPi5, test and production) have the same
instructions and the same section sizes as before. Only effect rows changed in
the kernel sources. Nothing to adopt or reject.

## 2026-12-25: #2182 and #1937 joined, TaskMutex operations by reference (#2158)

The commits of #2182 and #1937 stand on dbac86c85 now, whose compiler changes
move no kernel object; their two reviews above hold. After the join, 22
parameters of type `*TaskMutex` became `&TaskMutex`. `main.o`,
`main-production.o`, `kernel.elf` and `kernel-production.elf` of QEMU and RPi5,
the RPi5 debug object, four riscv32 kernels and the 127 linux_user objects are
byte for byte the same before and after that. No storage, allocation class or
lifetime changes.

## Issue #2182: per-CPU flags as cells, and the proof of a count of zero (linked images)

Against the base ada94d48b (`llvm-size`, and the disassembly by function):

| | QEMU | RPi5 |
|---|---:|---:|
| text, test image | +92 | +124 |
| text, production | +220 | +220 |
| data, bss, `usable_ram_start` | 0 | 0 |

The flags grow from a byte to a word and each CPU's activity from 8 to 16 bytes,
which falls into padding of the sections. The proof takes no storage and no
register. Context switch: no change. Timer tick: the same or fewer
instructions; the switch away from a kernel path is one call more. Syscall
entry: one `and` more in `kernel_activity_set`, because its cell is a word.
Nothing is allocated. Adopted.

## 2026-12-25: #2182 joined onto #2158, and the rules of #2472 and #2560 (linked images)

Against c68be35e4 the linked images grow by the numbers of the section above:
text +92 (QEMU) and +124 (RPi5) for the test images and +220 for both production
images; data, bss and `usable_ram_start` do not change. The two rules after the
join change no object: `main.o` and `main-production.o` of QEMU and RPi5 are byte
for byte the same before and after them. No storage or allocation class is added.

## 2026-12-25: byte views of untracked storage and align(N) in variants and tuples (#2481, #2075)

Compiler changes only. The commands of the QEMU, RPi5 and linux_user builds
gave 205 objects that are byte for byte the same with the compiler before and
after the change, and 21 riscv32 compiles did too. The one new object is the
program linux_user/aggregate_align. A variant or a tuple with an over-aligned
struct is larger now; no source of the kernel or linux_user has one.

## 2026-12-25: virtqueues and the DCBAA as `device access write` owners (#2550)

The linked images against those of the base (bfbb64eb6), in bytes of
llvm-size:

| Image | text | data | bss |
| --- | --- | --- | --- |
| QEMU test | +6620 | +88 | 0 |
| QEMU production | +6028 | +88 | 0 |
| RPi5 test | +5512 | +48 | -4096 |
| RPi5 production | +5480 | +48 | -4096 |

`usable_ram_start` does not change in any image. The text is the owners'
take and put around each request, the generated wrappers and their cleans, and
the start and reset of three queues; about 700 bytes are added on the submit
paths. The descriptor tables and avail rings moved from three structs to
globals of their own with whole cache lines. The DCBAA grew from 520 to 576
bytes, aligned to 1024. No allocation class is added.

The ceiling of test-only text on QEMU rises by 520 bytes: the receive
capability lost its two avail counters, so it travels in registers, and the
kernel's network probes spill and reload it.

## 2026-12-25: calls of extern functions stand in unsafe (#2137)

`unsafe` marks, inline wrappers and renamed assembly symbols. The 189 recorded
compile commands of the arm64, riscv32 and linux_user builds were run on the
tree before and after. In the optimized objects each function that existed
before has the same instructions, with two kinds of constant changed: the line
numbers that `src_loc()` passes in two EL0 programs, and the length of the
embedded file system `ext2.tkz` in two functions of the RPi5 objects. An
object gains the out-of-line body of its wrappers, 1264 bytes of text in the
QEMU `main.o`, which `--gc-sections` removes from the kernel. The object of the
EL0 payload grows by 272 bytes, and `ext2.tkz`, which holds the programs, by
160. In the `-g` image 34 more functions differ, because an argument is a
named local there, and the frames of 16 of them grow by 16 bytes. No data, bss
or allocation class changes.

## stack-kernel-10: the M2 line on the riscv32 line (linked images)

arm64 against main 5f3b35b3b: text grows by 11976 bytes in the QEMU kernel and
11376 in the RPi5 kernel, 11504 and 11500 in the production images; data by 96
and 56 bytes. The new storage is that of the two lines, reviewed above:
ext2_file_maps (4992), the virtio tables and their slots, and the owner words of
the regions. The allocator starts at the same address in both test kernels and
in the QEMU production kernel. The RPi5 production kernel's BSS grows by
253952 bytes, 249856 more than its storage: its .bss begins at 0x601000 now, so the DMA
arena, which is aligned to 256 KiB, moves from 0x600000 to 0x640000, and free
memory begins 256 KiB (64 pages) later than on the riscv32 line. That is padding which depends on
the size of the text and not a new object.

riscv32 against the riscv32 line 361cd96d8, since main has no core image: the
kernel image of the core lane grows by 2908 bytes of text and read-only data and
the slides image by 2868; BSS by 32 bytes. The embedded viewer keeps its 16 KiB
window on its stack now and not in its BSS. The deepest path of the RPi5 debug
kernel is 10208 bytes, all of its budget: the lines together had 10256, and the
record of a timed-out block request left the path of a read. Adopted.

## 2026-12-25: the scheduler's published PIDs are one word each (#2562)

The linked images against those of the base (180829cbc), in bytes of
llvm-size:

| Image | text | data | bss |
| --- | --- | --- | --- |
| QEMU test | -964 | -8 | 0 |
| QEMU production | -964 | -8 | 0 |
| RPi5 test | -908 | -8 | +4096 |
| RPi5 production | -876 | -8 | 0 |

`usable_ram_start` does not change in any image. The stop request's copy of the
scheduler state is gone, 192 bytes for four CPUs, and so is the live bit beside
each published PID, 8 bytes. In the RPi5 test image the shorter text lets bss
start one page lower, and it ends where it did, before the stacks. Context switch: the two publishers are 4 and 2 instructions
shorter on QEMU, 3 and 2 on RPi5. Timer interrupt: no change.

## 2026-12-25: smaller frames on the deepest debug paths (#2561, joined with #2562)

The linked images against those of the base (95ec0f594), in bytes of llvm-size.
The figures hold #2562, reviewed above, and #2561:

| Image | text | data | bss |
| --- | --- | --- | --- |
| QEMU test | -12 | -8 | 0 |
| QEMU production | -36 | -8 | 0 |
| RPi5 test | +132 | -8 | 0 |
| RPi5 production | +156 | -8 | 0 |
| riscv32 core | +232 | 0 | -96 |
| riscv32 slides | +232 | 0 | -96 |

#2561 alone adds 508 bytes of instructions to the QEMU kernel and 592 to the
RPi5 kernel: ten functions for arms of the system call dispatcher have a
prologue each. `usable_ram_start` does not change in any image and no
allocation class is added.

Deepest static path, in bytes:

| Image | before | after | budget |
| --- | --- | --- | --- |
| RPi5 debug | 10208 | 9568 | 10080 (was 10208) |
| QEMU debug | 10288 | 9600 | 10112 (was 10320) |
| RPi5 test | 7248 | 6912 | 7168 (was 7296) |
| QEMU test | 7344 | 7008 | 7264 (was 7408) |

## 2026-12-25: a probed pool record ends with its lock (#2140)

A change of the borrow analysis and of the IR interpreter, not of code
generation or of kernel source. The kernel object of each platform
(`main.o`) and the objects of the 128 linux_user programs, compiled by the
compiler of the base (7474ba15e) and by this one, are byte for byte the same.
No storage, allocation class or workload changes, so no image is measured.

## #2444 and #2540, the checks of region_pool_grow (linked images)

Against 361cd96d8. arm64: text grows by 880 bytes in the QEMU kernel and 800 in
the RPi5 kernel, 688 and 608 in the production images. No data or BSS symbol
changes its size, and the allocator starts at the same address. The riscv32
core object grows by 832 bytes. The growth is the address test, the second size
test and the callers' new arm in the functions that grow a pool. Every chunk
holds as many records as before, at the same addresses. Adopted.

## #2421, a generation word for each pool slot on 32-bit words

Against 27ff41090. arm64: every function of the QEMU and RPi5 kernel objects,
self-test and production, has the same instructions as before, so no image
changes. riscv32: the core object loses 544 bytes of text, because an
allocation and a hold no longer shift the generation into the slot's word; its
data and BSS are the same. A chunk already counted 8 bytes a slot, of which
riscv32 used 4, so every chunk holds as many records as before; the records
start 4 bytes a slot later in the chunk, rounded to 16. Adopted.

## #2418, #2489, #2228 and #2563, the riscv32 checks and the SIE instructions (linked images)

Against fd9da482f. arm64: the kernel objects and images are the same bytes, so
nothing changes. riscv32: each image of the linked core loses 148 bytes of text,
because one csrsi or csrci replaces a read, an operation and a write of sstatus.
A harness image loses 40 bytes for that and gains 212 or 228, its trap path
being two functions and the assembly that parts them. The bare images are the
same. Data and BSS keep their sizes. Adopted.

## #2450, #2409, #2508: compiler source check and build rules (reuse)

lib/byte_claim.ml and lib/function_value.ml gain attributes only, and
lib/generic_scope.ml names the types that its last arm took. The Makefile
changes are a check target and the prerequisites of the linux_user objects.
`main.o` and `main-production.o` of both arm64 kernels are byte for byte those
of 95ec0f594, so the measurement of stack-kernel-10 above stands.

## 2026-12-25: #2140, the M4 line and the compiler source check joined (linked images)

Against eb9696011, in bytes of llvm-size:

| Image | text | data | bss |
| --- | --- | --- | --- |
| QEMU test | +880 | 0 | 0 |
| QEMU production | +688 | 0 | 0 |
| RPi5 test | +800 | 0 | 0 |
| RPi5 production | +608 | 0 | 0 |
| riscv32 core | +140 | 0 | 0 |

These are the figures that the branches measured alone: region_pool_grow's
checks on arm64, and on riscv32 those (832) less the generation word (544) and
the SIE instructions (148). The allocator starts at the same address in each
arm64 image. The deepest static paths are the same as before the join. Adopted.

## #2568, #2452: rules of extern functions and declarations (reuse)

Compiler checks, their documents and tests. The generated frame code changes
only for an order of the fields that no kernel uses. `main.o` and
`main-production.o` of both arm64 kernels are byte for byte those of 471ee89fb,
so the measurement of the join above stands.

## #2452, #2446, #2567: arm ranges, stack depth of instances, debug stack slots (reuse)

A compiler rule, a build check with its table, and lifetime marks that the code
generator emits with `-g` only. `main.o` and `main-production.o` of both arm64
kernels are byte for byte those of 471ee89fb, so the measurement of the join
above stands. The debug kernels, which are no linked image of this review, have
a smaller deepest direct call path: 8704 bytes on QEMU and 8720 on RPi5, against
9744 and 9664 with the frames of generic instances counted. Adopted.

## The whole stack on main f5e480966 (linked images)

arm64 against f5e480966 (`scripts/space_delta.py`), riscv32 against the stack
before this join:

| Image | text | data | bss |
| --- | ---: | ---: | ---: |
| QEMU test | +12492 | +88 | +8192 |
| QEMU production | +11796 | +88 | +8192 |
| RPi5 test | +11876 | +48 | -8192 |
| RPi5 production | +11744 | +48 | -8192 |
| riscv32 core | +16148 | 0 | +9856 |

On arm64 this is what the branches of the stack brought and measured, with
ext2_file_maps (4992 bytes, #2521) the largest object; the BSS figures are steps
of page alignment. The first allocator page moves up by 8 pages on QEMU and not
at all on the RPi5. On riscv32 it is what main brought: one set of block_store
(8296 bytes) and file_lock_cell (1544). The deepest paths of the joined tree are
7072 bytes (QEMU), 6976 (RPi5) and 8624 (RPi5 debug), each within its budget.
The join adds no page pool, allocation class or lifetime. Adopted.

## #2591 and #2588, faster draws of the slide viewer, on d9044accb (linked images)

| Image | text | data | bss |
| --- | ---: | ---: | ---: |
| QEMU test | -328 | +8 | -4096 |
| QEMU production | -260 | +8 | -4096 |
| RPi5 test | -328 | +8 | 0 |
| RPi5 production | -264 | +8 | 0 |
| riscv32 core and slides | -344 | 0 | -768 |

block_cache_writes has one count per bucket (2048 to 512 bytes) and one new word
counts all writes. The first allocator page is where it was. The viewer on Linux
is a program of the test tree and adds nothing to a kernel. No pool, allocation
class or lifetime changes. Adopted.

## Pull requests #2586, #2587 and #2594, on e9d92e8d7 (linked images)

`scripts/space_delta.py e9d92e8d7`:

| Image | text | data | bss |
| --- | ---: | ---: | ---: |
| QEMU test | +7948 | 0 | +65536 |
| QEMU production | +7268 | 0 | +65536 |
| RPi5 test | +10324 | 0 | +49152 |
| RPi5 production | +9732 | 0 | +49152 |

syscall_scratch grows from 11696 to 76208 bytes: each of the four cores has room
for two paths of 4096 bytes and for 8192 bytes that a chain of scripts puts in
front of the arguments. The kernel stack holds no path any more. The first
allocator page moves up by 0x10000 on both.

An address space that maps something has a table of 1280 maps, which fills a
chunk of four pages; before, three address spaces shared such a chunk for their
bitmaps. The chunk goes back with the address space. An exec holds the pages of
its strings, one for an ordinary exec and 33 at most, until the new image is
mapped, and truncate holds one page for its path. No other pool or lifetime is
added. Adopted.

## Pull requests #2613 to #2616, on 7dfb8ebec (linked images)

`scripts/space_delta.py 7dfb8ebec`:

| Image | text | data | bss |
| --- | ---: | ---: | ---: |
| QEMU test | +5052 | +24 | 0 |
| QEMU production | +4940 | +24 | 0 |
| RPi5 test | +4492 | +24 | 0 |
| RPi5 production | +4476 | +24 | 0 |

One new pool, thread_group_pool, is the 24 bytes of data. Each process has one
record in it with its signals, action table and umask, which were in the process
record before; a page holds two. The record goes back with the last process
record that names it, and an empty page goes back to the allocator. The image
record and the program break moved to the address space, which already had a
record of its own. usable_ram_start does not move. The pools were not sampled in
a boot; the step to real threads (#2617) is the workload that shares these
records. Adopted.

## Pull requests #2617 and #2618 and the repairs of their review (linked images)

`scripts/space_delta.py 37b8c6274`:

| Image | text | data | bss |
| --- | ---: | ---: | ---: |
| QEMU test | +21780 | +8 | 0 |
| QEMU production | +21664 | +8 | 0 |
| RPi5 test | +34844 | +8 | -36864 |
| RPi5 production | +34544 | +8 | -36864 |

12697 bytes of the RPi5 text are the container of the provisioned files, which
holds the programs of the test disk. The 8 bytes are the order in which futex
waiters came. asid_cell grows from 96 to 160 bytes: it keeps the address space
of each core's number beside the number. No other BSS symbol changes: the
section of the RPi5 is shorter and the image span is as it was. usable_ram_start
moves up by 0x8000 on QEMU and not on the RPi5.

A thread is one process record of 1928 bytes, two in a page, and a kernel
stack; the address space, the descriptor table and the thread group are its
leader's. A futex waiter is 40 bytes in that record, so no wait allocates. A map
stays at 12 bytes with its new mark, and the table of 1280 maps in its chunk of
four pages. No pool or allocation class is new. The pools were not sampled while
threads ran; the main lane finds the process records back at their baseline
after the thread probes. Adopted.

## Pull requests #2623 and #2624 (no new measurement)

The Makefile changes: the CPython image is built for `kernelcheck-dma-qemu`,
which runs three commands from it, and its packages come from a release of this
repository. No kernel or compiler source changes, nor a rule or flag of a kernel
image, so the figures of the section above stand. Adopted.

## #2495 and #2536, arm64 programs at fixed addresses and rt_sigreturn (linked images)

Against 8bf337484. llvm-size text: QEMU +736 bytes in the test image and +560 in
production; .text of RPi5 production +512. The compressed USB disk image that the
RPi5 kernels carry grows by 3121 bytes, since /nested has three more test
programs. Data and .stack keep their sizes; .bss of RPi5 production is 4096 bytes
smaller because the data before it now ends in the next page, and every image
starts its usable RAM where it did. riscv32: the core objects lose 728 bytes of
text, with the same data and BSS. The load plan is no larger, and the debug
kernels stay in their stack budgets. The user address layout, the pools and the
lifetimes are the same. Adopted.

## #1841, #1844 and #1563, the shared tick and idle loop and the production root on riscv32 (linked images)

arm64 against 961621193, whose kernel sources are those of 2bfb1e7a0: llvm-size
text is QEMU +4 bytes in the test image and -12 in production, RPi5 +68 and +20.
Data, BSS and every data symbol keep their sizes, and usable RAM starts at the
same address; the loaded bytes differ, because functions moved between files.
riscv32 against 2bfb1e7a0: the core image has 4172 bytes more text and 784 more
BSS, the slides image 4160 and 784, for the tick, the full idle loop and the
platform's boot file. The new image of the production root has 1291485 bytes of
text, 16 of data and 1299944 of BSS, with its ext2 image inside. No pool, stack,
allocation class or lifetime changes. Adopted.

## #2578 and #2573, more system calls on riscv32 (linked images)

Against e9d9b6e60. arm64: llvm-size text of the test and production images is
QEMU +12 bytes and RPi5 -4; data, BSS, every data symbol and the start of usable
RAM are the same. riscv32: the slides image has 584 bytes more text, for the
offsets of the rv32 records and 23 rows of the number table (92 bytes), with the
same data and BSS. No pool, stack, allocation class or lifetime changes. Adopted.

## #2585, #1725 and #2581, the last system calls of riscv32 and its log queue (linked images)

Against c58b929a8. arm64: llvm-size text of the QEMU images is 252 bytes less
(test) and 268 less (production), for the arm of the three numbers that made a
process; data, BSS and every data symbol are the same. On RPi5 the kernel's own
text is 288 bytes less too, but the provisioning container, which holds the test
disk's files, has 2110 bytes more in the production image, for the program that
calls the three numbers. That moves the start of BSS there from 0x600000 to
0x601000, and the 256 KiB alignment of `rp1_dma_arena` then leaves a larger gap:
BSS +258048 bytes, and 256 KiB less usable RAM of the board's gigabytes. No symbol
grew; the next change of a few KiB in either direction moves it again. riscv32:
text -208 bytes in the slides and production images and +488 in the core image,
which has the new test; data and BSS the same. No pool, stack, allocation class or
lifetime changes. Adopted.

## The riscv32 line with the slide viewer's line, on d9044accb (linked images)

| Image | text | data | bss |
| --- | ---: | ---: | ---: |
| QEMU test | +168 | +8 | -4096 |
| QEMU production | +76 | +8 | -4096 |
| RPi5 test | +6880 | +8 | -4096 |
| RPi5 production | +6792 | +8 | -4096 |
| riscv32 slides | +7584 | 0 | +16 |
| riscv32 core | +4196 | 0 | +16 |

6710 bytes of the RPi5 text are usb_provision_container, the test disk with the
new test programs. The 256 KiB that #2585's section saw lost on RPi5 production
are not lost here: they came from BSS moving over 0x600000, and d9044accb's lies
above that already. The image ends where it did (0x1828000), and so does every
first allocator page. block_cache_writes (-1536) pays for the riscv32 line's 784
bytes of BSS. The production image of riscv32 is new: 1310761 bytes of text and
1308968 of BSS with its file system inside. The deepest paths are 7072 bytes
(QEMU), 6976 (RPi5) and 8592 (both debug kernels), within their budgets. The join
adds no pool, allocation class or lifetime. Adopted.

## 2026-12-27 D5200: the park target check in kernelbuild (reuse)

The Makefile adds one line to the QEMU gdb-helper-names rule, which runs
scripts/buildcheck_gdb_park_target.py on the linked debug kernel. No compile or
link command changes, so every image is as the record of 772fdd51 measured it.


## 2026-12-27 pull request #2715: the record lock wait (linked images)

Against main 81e557057, scripts/space_delta.py. F_SETLKW keeps its waiters in a
table of 64 beside the 64 locks: file_lock_cell 3088 to 5160 bytes on both
targets. Test text grows 3168 bytes on QEMU and 3520 on RPi5, production text
3152 and 3456. QEMU's usable_ram_start moves 32 KiB (0x41298000 to 0x412a0000),
RPi5's stays at 0x1880000. No per-process or per-thread record grows. Adopted.
A table in place of allocation keeps the wait from failing for memory.
## #1182, #2158: the init budget, and no raw pointer from `&T` (reuse)

A build check, and a compiler rule that refuses programs and emits no other
code. No `.tkb` file changed. The 159 objects and linked images that
`make kernelbuild` leaves for both arm64 kernels are byte for byte those of
d9044accb, so the measurement of the stack above stands. Adopted.

## #2140: witnesses that end with the lock (linked images)

Against 3e1f6cf43 (`scripts/space_delta.py`). The rule is one of the checker and
emits no code. The kernel source has a second token type for the process states
that the run lock protects, with two small functions of its own that end a
token. Text grows by 160 bytes in the QEMU kernel and 152 in the RPi5 kernel,
152 and 160 in the production images. Data and BSS are unchanged, and the
allocator starts at the same address. In the kernel objects every other function
has the same instructions. No pool, allocation class or lifetime changes.
Adopted.

## #2137: a read through a raw pointer needs `unsafe` (linked images)

Against 2b13450c6, image by image. The rule is one of the checker and emits no
code. Every optimized QEMU kernel is byte for byte the same. The optimized RPi5 kernels
differ in two bytes each, the line number 4028 instead of 4027 that one probe of
the embedded user payload reports: a comment line was added above it. In
the two debug kernels, built without optimization, four accessors no longer keep
a pointer in a local and text falls by 32 bytes. Text, data and BSS of the
others are unchanged, so the measurement of the stack stands. Adopted.

## #2137: making an authority, and an access through `*io T`, need `unsafe` (linked images)

Against 569498372, function by function. The rules are ones of the checker and
emit no code. Three constructors that several sites now share are inline or
small: the one of the unlocked cell guard was a call before, and so was the
function that reads the level of a frame. Text falls by 344 bytes in the QEMU
and RPi5 kernels, and by 240 and 256 in their production images.
`frame_level` is 28 bytes longer and makes one call less,
`virtio_queue_reclaim_block` is 20 bytes longer and gives its reset token back
later, and `frame_handmade_kernel`, a test function, is 20 bytes longer. Data,
BSS and the end of the image are unchanged. No pool, allocation class or
lifetime changes, so the measurement of the stack stands. Adopted.

## #2137: `unsafe fn`, and built-ins that count as one (linked images)

Against 78722b9aa. The rule is one of the checker and emits no code. The
QEMU kernel and its production image are byte-identical, and the optimized
QEMU kernels of the race windows keep their sizes. The RPi5 kernels embed the
fixture disk image, which is 2,283 bytes smaller when compressed: each EL0
program got copies of two inline wrappers, 364 bytes, and six programs are
now linked without symbols, which gives back more. Free blocks of that image:
147, 140 before, with a floor of 128. RPi5 text falls by 2,288 bytes, BSS
starts one page earlier, and the end of the image is unchanged. No pool,
allocation class or lifetime changes, so the measurement of the stack stands.
Adopted.

## #2137: the kernel's functions that depend on their arguments (linked images)

Against 9da0ab876, function by function. The production images lose 1,268
bytes of text (QEMU) and 1,140 (RPi5), the test kernels about 3,000. A pool
that shrinks or cannot grow gives its chunk back as a region: one new function
of 88 bytes takes the place of an address and a length worked out in each
pool, 44 to 56 bytes in each of eleven and 32 in most growth functions.
`tcp_frame_take`, `tcp_retx_take`, `ext2_position_free` and
`ext2_inode_discard` lose the same branch. The generated pool functions keep
their sizes under other names. Nothing on a system call, interrupt or packet
path grows; `profile_core_allocate` is 16 bytes longer and the two functions
that arm a stack's poison 4 bytes. Data and BSS are unchanged. No pool,
allocation class or lifetime changes, so the measurement of the stack stands.
Adopted.

## #2137: wrappers for the system calls of the EL0 programs (linked images)

Against the section above. No kernel source changes: QEMU's production image
keeps its size to the byte. RPi5's grows by 3,456 bytes of text, since it holds
the fixture image, and that is 3,449 bytes longer after compression. Each
program gets a copy of each wrapper that it uses, 32 to 64 bytes and a symbol,
which nothing calls: the calls themselves are inlined. The payload grows by 720
bytes of text. Free blocks of the image: 147 before, 143 now; the floor is 128.
Two calls keep their mark because the wrapper would take a block in each of two
programs. Adopted.

## #2137: the whole branch on the riscv32 line, cc372a919 (linked images)

The sections above from #1182 on were measured on d9044accb. This one is
`scripts/space_delta.py` on the joined tree.

| Image | text | data | bss |
| --- | ---: | ---: | ---: |
| QEMU test | -312 | 0 | 0 |
| QEMU production | +1352 | 0 | 0 |
| RPi5 test | -4400 | 0 | +8192 |
| RPi5 production | -2704 | 0 | +4096 |

No data or BSS symbol changes size; the BSS of RPi5 grows by an alignment gap.
The first allocator page is the same on both boards. Production text grows on
QEMU where threads (#2373) and the borrow rule (#2135) meet: a thread's record
and its group's signals are two objects that nothing shows to be apart, so the
signal functions read the thread's state by value first. The paths without a
signal make the same calls as before; one that takes a signal makes one or two
lookups more. Thread links and the copy of the signal actions at a fork read
before they write in the same way. The test disk gives 8 blocks back: 138 free,
floor 128. The deepest paths are 7056 bytes (QEMU), 6960 (RPi5), 8592 and 8608
(debug kernels), within their budgets. No pool, allocation class or lifetime
changes. Adopted.

## 2026-12-27 #2737: the list of waits with interrupts masked (linked images)

Against 9e96367f1, scripts/space_delta.py. The compiler writes one more facts
table and reads a guard handed on as a usize as a save; three extern declarations
in process.tkb gain an effect word and no code. Section sizes are the
same on all four images, both production images are byte-identical, and
usable_ram_start does not move. riscv32 images not measured. No pool, stack,
allocation class or lifetime changes. Adopted.

## 2026-12-27 #2735: the user data abort runs with IRQs open (linked images)

Against 96775726c, scripts/space_delta.py. The data-abort entry opens IRQs and
leaves through kernel_syscall_resume_return, and irq_mask_reset_el0 is no longer
an assembly entry. Text is 164 bytes smaller on all four images; data and BSS
keep their sizes, and usable_ram_start does not move. riscv32 images not
measured. No pool, stack, allocation class or lifetime changes. The path can now
take one nested IRQ frame on the process's kernel stack, as a syscall does.
Adopted.

## 2026-12-27 #51: stage A of the join of the AMD64 branches onto the M2 line (linked images)

Against m2-next 689190cf4, scripts/space_delta.py. The joined branches are
amd64-land, masked-wait-fix, amd64-numbers and amd64-lane. Text grows by 1440
bytes (QEMU) and 1452 bytes (RPi5) in the test images, and by 940 and 1064
bytes in the production images. RPi5 data grows by 8 bytes and its BSS shrinks
by 4096 (8192 in the production image); QEMU data and BSS keep their sizes.
usable_ram_start does not move. The data and BSS symbols that changed are the
virtio and interrupt line names of #2702 and #2693, each at its old size. The
deepest paths are 7104 bytes (QEMU main.o), 7008 (RPi5), 8752 and 8768 (debug
kernels), within their budgets. The QEMU compile allocates 1033 million words
of a 1100 million budget. riscv32 images not measured. No pool, allocation
class or lifetime changes. The canonical system call record (#2707) is a stack
object of the dispatcher. Adopted.

## ACPI table reader review (#2672)

Measured 2026-12-27 with `scripts/space_delta.py 9e96367f1`, the base of the
change. No kernel target compiles `kernel/boot/acpi.tkb` or
`kernel/lib/boot_hardware.tkb`: text, data, BSS and `usable_ram_start` of
both linked arm64 test kernels are unchanged, and both production images are
byte-identical. riscv32 images were not measured; no riscv32 target names
either file. On the future x86 image the facts are one record of about 1 KiB
(64 CPU ids, 8 line controllers, 16 legacy routes, 8 PCI windows), which is
not measured until a kernel holds one.

## PCI, MSI and I/O APIC review (#2701)

Measured 2026-12-27 with `scripts/space_delta.py 5ed13b18b`, the base of the
change. No kernel target compiles `kernel/drivers/pci/`,
`kernel/lib/device_mmio.tkb` or `kernel/arch/amd64/`: text, data, BSS and
`usable_ram_start` of both linked arm64 test kernels are unchanged, and both
production images are byte-identical. riscv32 images were not measured; no
riscv32 target names these files. On the future x86 image the new storage is
the caller's: the scan's list of at most 64 functions, one record for each
function that a driver reads, and one record of at most 8 I/O APICs. None is
a global, and none is measured until a kernel holds one.

## virtio-pci transport review (#2673)

Measured 2026-12-27 with `scripts/space_delta.py c043d4751`, the base of the
change. No kernel target compiles `kernel/drivers/virtio_pci_transport.tkb`
or `kernel/arch/amd64/kernel/virtio_bus.tkb`, and arm64 reaches the MMIO
transport through `kernel/arch/arm64/kernel/virtio_bus.tkb`: text, data, BSS
and `usable_ram_start` of both linked arm64 test kernels are unchanged, and
both production images are byte-identical. riscv32 images were not measured;
no riscv32 target names these files. On the future x86 image the transport
adds two write-once device records of four windows each and ten words of
state, and maps at most 64 KiB of a notify structure for each device. None is
measured until a kernel holds it.

## 2026-12-27 #51: stage B of the join of the AMD64 branches (linked images)

Against stage A (87beff0a1), scripts/space_delta.py. The joined branches are
amd64-entry, amd64-acpi, amd64-pci and amd64-virtio-pci. Both production images
are byte-identical, and the section sizes of the test images, the data and BSS
symbols and usable_ram_start do not change. Stack depths are those of stage A.
The QEMU compile allocates 1033 million words of a 1100 million budget. The new
kernel files have no kernel target yet. riscv32 images not measured. No pool,
stack, allocation class or lifetime changes. Adopted.

## The sigwait set and the group status read (#2141)

Against 0cf7846fa (2026-12-28, `scripts/space_delta.py`), text grows from
753,148 to 753,260 bytes in the QEMU production kernel and from 4,222,208 to
4,222,264 bytes in the RPi5 one, and by 192 and 184 bytes in the test
kernels, 72 of which are the boot probe for the sigwait set. Data, BSS and
usable RAM are unchanged, and the kernel memory map check passes. The change
adds no record, pool or allocation. It was not run on a board.

## 2026-12-28 #2141, #2740: the join of the two fixes (linked images)

Against origin/main 02ae0ff79, `scripts/space_delta.py`, for the head that
joins the sigwait set and group status read (#2141) with the mask walk that
reads `masks_irq` on an extern fn (#2740). Test text grows from 999,524 to
999,716 bytes (QEMU) and from 4,469,508 to 4,469,692 (RPi5); production text
from 754,088 to 754,200 and from 4,223,272 to 4,223,328. Data, BSS and
`usable_ram_start` do not change, no data, BSS or read-only data symbol
changes size, and the kernel memory map check passes. The deepest paths are
7104 bytes (QEMU main.o), 7008 (RPi5) and 8768 (RPi5 debug), within their
budgets. The QEMU compile allocates 1,046,688,494 words against 1,033,292,670
of the base and a budget of 1,100 million: the compiler now also writes
`skeleton.tsv`. riscv32 images not measured. No pool, allocation class or
lifetime changes. It was not run on a board. Adopted.

## 2026-12-28 #2816: the end-of-run page walk holds the page lock (linked images)

Against origin/main a9b7f521b, `scripts/space_delta.py`. Test text grows from
999,716 to 999,732 bytes (QEMU) and from 4,469,692 to 4,469,740 (RPi5);
production text from 754,200 to 754,252 and from 4,223,328 to 4,223,364. Data
grows by 8 bytes in all four images, the count of pages that the allocator
could not take back (`page_abandoned`). BSS and usable RAM are unchanged and
the kernel memory map check passes. No record, pool or allocation class is
added. Adopted: the count is the only sign of a lost page. Not run on a board.
#2577 (compiler refusals and facts) and #2781 (the land builds the AMD64 entry
image), published with it, leave the four images as they are.

## 2026-12-29 #2656: the PL031 RTC epoch at boot (linked images)

Against origin/main e6f841bee, `scripts/space_delta.py`. Test text grows from
999,732 to 1,000,708 bytes (QEMU) and from 4,469,740 to 4,469,932 (RPi5);
production text from 754,252 to 755,036 and from 4,223,364 to 4,223,556.
Data grows by 24 bytes on QEMU (`pl031` and `wall_clock_epoch`, 8 bytes each
plus alignment) and by 16 bytes on RPi5 (`wall_clock_epoch` plus alignment).
BSS and `usable_ram_start` are unchanged, no read-only data symbol changes
size, and the kernel memory map check passes. Both production images differ
in their code and data bytes. No record, pool, allocation class or lifetime is
added; the new state is one boot-written epoch word and the PL031 register
window. Adopted. Slice 2 (clock_settime and clock_getres) and the RPi5 clock
source (#2651) are not in this measurement.

Follow-up commit 8c025e234 aligned scripts/qemu.sh's default RTC to
base=2023-11-14T22:13:20,clock=vm (epoch 1700000000) and the QEMU test-root
epoch range constant to 1700000000. scripts/space_delta.py against
origin/main e6f841bee gives the same section and symbol table.

Follow-up 2 (73f09563b) floors the RTC epoch at 1700000000, subtracts the
uptime noted at the read, and gives the interactive shell/canary runner
-rtc base=utc. Against origin/main e6f841bee, scripts/space_delta.py measures
test text 1,000,980 bytes on QEMU (was 1,000,708) and 4,470,060 on RPi5 (was
4,469,932); production text 755,308 on QEMU (was 755,036) and 4,223,684 on
RPi5 (was 4,223,556). Data, BSS, usable_ram_start and read-only symbols are
unchanged from the first review.

## #2260 getppid review (reuse)

Incremental review for issue #2260 on top of e6f841bee. Syscall 173 now reads
the process family parent link under ProcessRunGuard and returns the parent
pid (0 for PID 1, 1 for a reaped-parent orphan) instead of returning 0. The
change adds no record, pool, allocation class, lifetime, stack frame, global
or device window; it only reads fields that already exist and calls the
existing handle helpers. The linked-image storage and allocation figures of
the #2816 entry stand. Production text grows only by the new helper and its
call, which is not separately measured in this reuse review. The QEMU
fixtures view checks the getppid, shell-ppid and timeout lines on the test
kernel and the production fixture disk checks the same fixture lines.
Adopted.

## #2394 read-only /proc files (incremental, reuse)

GitHub issue #2394 adds read-only `/proc/meminfo`, `/proc/mounts`,
`/proc/uptime`, `/proc/stat`, `/proc/loadavg` and `/proc/version`, lists
them from the `/proc` root, and fills `sysinfo(2)`'s allocator totalram and
freeram fields for BusyBox `free`. The change adds no global, pool, slot,
header, allocation class or retained page, and uses the existing page
allocator count walk under its lock. The QEMU and RPi5 production links at
`a24b1b351` measure text 758624 and 4232976 bytes, data 3320 and 4368, and
BSS 18460672 and 19054592. The existing storage and allocation measurements
are reused because none of those behaviours changes; the linked stack
budgets also pass with 160 B left on both targets. RPi5 hardware was not
run, and a fresh `space_delta.py` base comparison was not run in this
checkout because its build target name contains rpi5.

## 2026-12-27 #2732, #2756: neutral boot wording and one diagnostic (linked images)

Against join-a 87beff0a1, scripts/space_delta.py. The platform passes the boot
source's name to the `memory:` lines, the other neutral lines got shorter, and
the compiler's raw translation message names its architecture. Text grows by 96
bytes (QEMU) and 104 bytes (RPi5) in both the test and the production images;
the production image files are 64 and 56 bytes smaller. Data and BSS keep
their sizes, no data, BSS or read-only data symbol changes size, and
usable_ram_start does not move. The QEMU compile allocates 1033 million words
of a 1100 million budget. riscv32 images not measured. No pool, stack,
allocation class or lifetime changes. Adopted.

## #2612, a call on an open file resolves its descriptor once (linked images)

Linked kernels of the change against main 26a6e3a25, `scripts/space_delta.py`.
Production text: QEMU 749,956 to 756,872 bytes (+6,916) and RPi5 4,222,768 to
4,230,828 (+8,060). Test text: QEMU 996,604 to 1,005,112 and RPi5 4,470,312 to
4,479,988. The growth is the handlers of a held file beside the ones that go by
number, which the frameless dispatch keeps. Production data and QEMU's
production BSS are the same, and RPi5's production BSS span is 8,192 bytes
shorter from an alignment gap. The test image adds 40 bytes of data and five
words of BSS for the fixture, and RPi5's embedded disk grows by 1,124 bytes for
`/bin/protocol-trace`'s cases; usable_ram_start does not move. No pool, slot,
header or allocation class changes: what a call holds is a value on its own
stack.

Adopted: a call on an open file takes fewer instructions for this text. The
deepest static stack path of the test kernel is 7,200 bytes on QEMU and 7,104
on RPi5, 64 bytes within its budget on each. riscv32's image size was not
measured.

## #2739 user ABI record declarations (measured)

struct statx is declared as `LinuxStatx` for its offsets and size, and arm64's
`struct LinuxStat` asserts every field's offset. Both are compile-time only.
`scripts/space_delta.py 489de775a`: text, data, BSS and `usable_ram_start` of
`kernel.elf` are the same on QEMU and RPi5, no data, BSS or read-only symbol
changed size, and both `kernel-production.elf` images are byte-identical to the
base. The riscv32 images, which have the statx writer, were not measured; the
writer's offsets and size are the same numbers as before.

## #2739 arm64 signal frame offsets named (measured)

arm64's `signal_frame.tkb` names as constants the offsets that it wrote inside
expressions (the ucontext, the FPSIMD record's size, FPSR, FPCR and vector
words), so that the user ABI check compares them. Linked on QEMU and RPi5,
`kernel.elf` and `kernel-production.elf` are byte-identical to the images of
the commit before. Nothing else in the change is in a kernel image.

## 2026-12-28 #2671: the first linked AMD64 boot image

This is the measurement that the last review asked for. `make
amd64-boot-image` links `kernel/build/amd64/takibi.efi`, 24576 bytes, which
has never run. `llvm-size` of its `kernel.elf`: text 16 KiB, read-only data
4 KiB, data 0, BSS 648 KiB. The BSS, from `llvm-nm`:

| Storage | KiB | Needed after the boot |
| --- | --- | --- |
| kernel page tables (`amd64_kernel_tables`, 64 pages and the count) | 260 | yes |
| first mapping's tables (`efi_entry.S`) | 140 | no |
| boot stack and its guard page | 132 | yes, until a task stack replaces it |
| firmware memory map buffer | 64 | until a page allocator has read it |
| NMI and double fault stacks with their guard pages | 40 | yes |
| GDT, TSS, IDT and their pointers | 8 | yes |
| firmware call variables | 4 | no |

Assessment: adopted. Page tables are 400 KiB of the 648. The first mapping's
tables and the firmware call variables (144 KiB) are dead once the kernel's
tables are loaded, and the memory map buffer (64 KiB) after a page allocator
has read it. Returning them needs that allocator, which AMD64 does not have,
so nothing is built now. Against join-final (7ddb0adf2),
`scripts/space_delta.py`: text, data, BSS and `usable_ram_start` of both
linked arm64 test kernels are unchanged, and both production images are
byte-identical. riscv32 images not measured; no riscv32 target names these
files.

## AMD64 interrupt line review (#2763)

Measured 2026-12-28 against the base 7ddb0adf2: both arm64 kernels built at
the base and at the change in the same worktree path, and every linked image
and object under `kernel/build/qemu` and `kernel/build/rpi5` compared by
sha256. All 101 are identical, with `main.o` and the kernels rebuilt: text,
data, BSS, stack depths and `usable_ram_start` do not change. riscv32 images
were not measured; no riscv32 target names these files. No kernel target
compiles `kernel/arch/amd64/kernel/irq_line.tkb`. Compiled alone for x86-64 it
holds 416 bytes of BSS: 272 for the I/O APICs, which the platform's own
storage held before, and 144 for two message lines, four cores' APIC ids and
the route claim. No pool, stack, allocation class or lifetime changes on any
built image. Adopted.

## 2026-12-28 #51: the join of nine finished branches (linked images)

Joined: #2732 and #2756, #2137, #2612, #2739 and #2741, #2764, #2671, #2778,
#2786 and #2763. Linked kernels of the join against origin/main 3870fa4f2,
`scripts/space_delta.py`. Production text: QEMU 754,200 to 760,988 bytes
(+6,788) and RPi5 4,223,328 to 4,233,764 (+10,436). Test text: QEMU 999,716
to 1,008,064 (+8,348) and RPi5 4,469,692 to 4,481,712 (+12,020). The growth
is the handlers of a held file of #2612, whose own review above measured
+6,916 and +8,060 production bytes against an older main; the rest of the
join is not attributed branch by branch. Test data grows by 40 bytes on both
for the #2612 fixture's five words. Production data and QEMU's BSS are the
same. RPi5's BSS span is 8,192 bytes shorter; no data or BSS symbol but the
fixture's changed size, so it is alignment. RPi5's embedded disk grows with
`/bin/protocol-trace`. usable_ram_start does not move. The deepest static
stack path of the test kernel is 7,184 bytes on QEMU and 7,088 on RPi5, 80
bytes within its budget on each; the debug images have 320 bytes left and the
AMD64 boot image 256. No pool, slot, header or allocation class changes on an
arm64 image. riscv32 image sizes were not measured.

Adopted: the growth is what #2612's review adopted, and the other branches
add no arm64 storage.

## 2026-12-28 #51: the join of nine branches, replayed on the page walk fix (linked images)

The join above, replayed on the branch that holds #2816, #2577 and #2781,
measured again against that branch's head d9aa64f3 with
`scripts/space_delta.py`. Production text: QEMU 754,252 to 761,040 bytes
(+6,788) and RPi5 4,223,364 to 4,233,800 (+10,436). Test text: QEMU 999,732 to
1,008,080 (+8,348) and RPi5 4,469,740 to 4,481,760 (+12,020). Test data grows
by 40 bytes on both, production data is the same, QEMU's BSS is the same and
RPi5's BSS span is 8,192 bytes shorter. usable_ram_start does not move and the
kernel memory map check passes. Each difference equals the one of the join on
its earlier base. The deepest static stack path of the test kernel is 7,184
bytes on QEMU and 7,088 on RPi5, 80 bytes within its budget on each, as
before. Not run on a board; riscv32 image sizes were not measured.

Adopted: the replay adds no storage and no code of its own.

## 2026-12-30 #51: the join of nine branches, replayed on main 367b3a637 (linked images)

The join above, replayed on main with its symlink path lookup, /proc files,
getppid and RTC changes, measured against 367b3a637 with
`scripts/space_delta.py`. Production text: QEMU 764,908 to 771,648 bytes
(+6,740) and RPi5 4,238,620 to 4,245,648 (+7,028). Test text: QEMU 1,009,912 to
1,018,220 (+8,308) and RPi5 4,484,336 to 4,492,980 (+8,644). Test data grows by
40 bytes on both, production data is the same, QEMU's BSS is the same and
RPi5's BSS span is shorter by 8,192 bytes in production and 4,096 in the test
image. usable_ram_start does not move and the kernel memory map check passes.
RPi5's embedded disk grows by 219 bytes, not by 3,572 as on the earlier base:
`/bin/protocol-trace` is now linked without symbols, because the fixture image
had 127 free blocks under its floor of 128 and has 132 with it. The deepest
static stack path of the test kernel is 7,184 bytes on QEMU and 7,088 on RPi5,
80 bytes within its budget on each and 80 more than main's; the debug image has
320 bytes left and the AMD64 boot image 256. The QEMU compile allocates 1,063
million words of a 1,100 million budget (main: 1,061). Not run on a board;
riscv32 image sizes were not measured.

Adopted: the growth is what #2612's review adopted. The fixture image has four
free blocks over its floor, so the next program or larger script meets it.

## 2026-12-31 #2738: the deferred stack release, joined on main 76cae8aaf (linked images)

`scripts/space_delta.py origin/main`, both arm64 kernels. The branches add the
first opened places of the masked-wait issue, the deferred release of kernel
stacks and the reap of a root that no CPU has loaded.

| | QEMU | RPi5 |
|---|---|---|
| test image text | +4,356 | +6,092 |
| production image text | +4,340 | +6,004 |
| data | +32 | +32 |
| BSS span | unchanged | -8,192 |
| usable_ram_start | unchanged | unchanged |

Five data symbols are new or grow by 8 bytes: the arena lock, the two counts
of retired and flushed stacks, the retired host list and one process queue.
The RPi5 text holds `usb_provision_container`, which grows 1,929 bytes. The
release stack budget keeps 80 bytes on both targets, as on main. The fixture
image has 131 free blocks over a floor of 128 (main: 132). riscv32 and AMD64
image sizes were not measured; riscv32 gains one invalidation function.

A removed process now keeps its stack run (8 pages) and one process record
until the next drain: the idle loop, a return to EL0 from an interrupt, or
the making of a process. A process is made only after a drain, so listed
stacks do not cost it its own stack pages. No workload was run for this
measurement and no stack watermark was read. Adopted.

## #2868 reverted fixes refused at compile time (incremental, reuse)

GitHub issue #2868 adds `scripts/buildcheck_reverted_controls.py` to
`kernelbuild-check`: four compiles of the kernel with a fixed defect put back,
each of which the build refuses. It changes the `Makefile` and host scripts
only. No kernel or compiler source, link script or image flag changes, so no
production image, global, pool, slot, header, allocation class or retained
page changes, and the measured figures of the entry above stand. The host
cost, about 10 CPU seconds per `kernelbuild-check`, is not a figure of this
page's images. Adopted.

## #2868 the owed reader wake of a settings change (incremental, measured)

`terminal_settings_install` now returns the reader wake it owes as an erased
linear view. `scripts/space_delta.py` against `origin/main` at `367b3a637`
measures, on the test-root images, text 1009912 to 1010008 (QEMU) and 4484336
to 4484400 (RPi5) bytes, and on the production images 764908 to 764996 and
4238620 to 4238684 bytes. Data, BSS, `usable_ram_start` and every data and
read-only data symbol are unchanged, and no pool, slot, header, allocation
class or retained page is added. The growth is the out-of-line empty function
that ends the view and the branches of the three-way result. The bytes of both
production images change, so their behaviour is not covered by the base's
board runs. Adopted.

## #2868 retries take evidence of their step (incremental, measured)

The parked retry of a TCP connection lock takes the waiter publication, and
the retry of a fatal exit takes evidence that the signal is pending again.
The linked images of `9f32f7354` against those of `eaf2cd637` (the entry
above) measure text 1010008 to 1010096 (QEMU) and 4484400 to 4484488 (RPi5)
bytes on the test-root images, and 764996 to 765092 and 4238684 to 4238772
bytes on the production images. Data, BSS, `usable_ram_start` and the name
and size of every data and read-only data symbol are unchanged, and no pool,
slot, header, allocation class or retained page is added. The growth is not
attributed symbol by symbol. The bytes of the production images change, so
the board runs of the base do not cover them. Adopted.

## 2026-12-31 run 1: #2868 and #2137 C1 on main 76cae8aaf (linked images)

The #2868 refusals, evidence views and allocation claims, #2519 and the #2137
C1 printer slices, measured together against `origin/main` at `76cae8aaf` with
`scripts/space_delta.py`. Production text: QEMU 771,648 to 775,248 bytes
(+3,600) and RPi5 4,245,648 to 4,249,760 (+4,112). Test text: QEMU 1,018,220
to 1,027,008 (+8,788) and RPi5 4,492,980 to 4,502,096 (+9,116). The bytes of
both production images differ. Data and production BSS are unchanged, and so
is `usable_ram_start`. The RPi5 test image's BSS span is 12,288 bytes shorter
with no data or BSS symbol changing size, so it is read here as padding before
an aligned object; that was not checked address by address. No read-only data
symbol changes size and the kernel memory map check passes. No pool, slot,
header, allocation class or retained page is added. The deepest static stack
path of the test kernel is 7,184 bytes on QEMU and 7,088 on RPi5, 80 bytes
within its budget on each, as on main. The fixture image keeps 132 free blocks
over a floor of 128. The test-only text of the test image grew, and its
ceilings in `scripts/test_production_delta.tsv` are raised by 3,584 bytes on
QEMU and 3,508 on RPi5. Production growth is not attributed change by change;
DECISIONS.md records 3,316 and 3,852 bytes for C1 alone on an earlier base.
Not run on a board; riscv32 and AMD64 image sizes were not measured.

Adopted: most of the production growth is the slice printers, whose price the
maintainer adopted with #2137 C1; the rest is the #2868 views and claims.

## 2026-12-31 run 1 rebased on main 8a7edc7b: #2868 and #2137 C1 (linked images)

The run 1 entry above, measured again after a rebase that brought in #2738 and
#2030, with `scripts/space_delta.py` against `origin/main` at `8a7edc7b8`.
Production text: QEMU 777,316 to 780,916 bytes (+3,600) and RPi5 4,252,772 to
4,256,948 (+4,176). Test text: QEMU 1,025,352 to 1,034,140 (+8,788) and RPi5
4,501,600 to 4,510,724 (+9,124). The bytes of both production images differ.
Data is unchanged, and so is QEMU's BSS; RPi5's BSS span is shorter by 4,096
bytes in production and 8,192 in the test image with no data or BSS symbol
changing size. `usable_ram_start` is unchanged on both production images and
the RPi5 test image. On the QEMU test image it moves 32,768 bytes up, from
0x412a8000 to 0x412b0000: the stack section starts on a 32 KiB boundary, main's
BSS ended exactly on one, and the added text pushes it past. No pool, slot,
header, allocation class or retained page is added. The deepest static stack
path is 7,200 bytes on QEMU (64 left) and 7,088 on RPi5 (80 left), as on main,
and the fixture image keeps main's 131 free blocks over a floor of 128. The
test-only text ceilings are raised over main's by 4,360 bytes on QEMU and 4,300
on RPi5 with no symbol added: 113 and 112 test-only functions grow, the largest
by 376 bytes. riscv32 and AMD64 image sizes were not measured.

Adopted: the production growth is the slice printers and the #2868 views and
claims, as in the entry above. The QEMU test image's 32 KiB step is an
alignment boundary, not new storage.

## #2910 test fixture reuse

Issue #2910 declares `mmu_off` on the entry of
`kernel/tests/debug_return_abi/fixture.tkb`, a QEMU test image of its own that
is linked into no kernel. No kernel source, layout or allocation changes, so
the #2738 measurement above is reused.

## 2026-12-31 pull request #2931: byte rings, epoll, pty and one TCP engine (linked images and RPi5 pool samples)

Pull requests #2916 to #2931, measured with `scripts/space_delta.py` against
`origin/main` at `460dd28f7`. No follow-up commit on them changes a kernel
source.

Linked images, production: text QEMU 780,916 to 828,988 bytes (+48,072) and
RPi5 4,256,948 to 4,343,876 (+86,928), of which the embedded
`usb_provision_container` is 37,369. Data grows by 24 and 32 bytes. QEMU's BSS
is unchanged and RPi5's BSS span is 86,016 bytes shorter. Test images: text
+43,960 (QEMU) and +83,312 (RPi5), BSS +4,096 and -77,824, and
`usable_ram_start` 32,768 bytes up on the QEMU test image and unchanged on the
RPi5 one. The largest new symbols are `pty_addresses` and `pty_generations`,
2,048 bytes each. riscv32 and AMD64 image sizes were not measured.

New allocation classes, all from the page allocator and none taken at boot:

- `ByteRing` pages (`kernel/mm/byte_ring.tkb`), the buffer of a pipe, a
  socketpair direction, a TCP connection's received bytes and a pty's output:
  up to 64 KiB per ring, taken as bytes are written and returned as they are
  read; an empty ring keeps one page. A pipe record was 4,200 bytes with its
  buffer inside and is now 512, so an idle pipe holds less and a full one up to
  64 KiB instead of 4 KiB.
- An open pty takes four pages (three input arrays and the echo page) until
  its last close, and there are at most 256.
- An epoll instance is a pooled record of 3,448 bytes, with up to 31 further
  blocks of 32 items.
- TCP keeps what was sent and not acknowledged in one `segment` pool (1,560
  bytes each, 8 KiB chunks) in place of the `retx` and `frame` pools, up to
  64 KiB of payload per connection.

No limit on the sum of these over all processes is added; each take that finds
no page fails the call that made it.

Pool samples, RPi5, from one `make kernelcheck-rpi5` on `617cd3d93`. That run
ended red afterwards on the parked trigger #680 (34,249 contended pool lock
acquires, threshold 26,840), so these are samples of a run that did not pass.
At boot the pools hold what they held before: `process` one 16 KiB chunk and
`image`, `fd_context`, `fd_block`, `object` and `thread_group` one 4 KiB chunk
each; `tcp`, `segment`, `pipe`, `epoll`, `backing` and `mmap_region` hold
nothing. At the end of the bounded phase: `process` 64 KiB, `mmap_region`
16 KiB, `segment`, `fd_block` and `object` 8 KiB, `backing`, `image`,
`fd_context` and `thread_group` 4 KiB. Record sizes against an earlier RPi5
sample (tree `37d728a5f`, not the merge base): `tcp` 192 to 640, `object` 224
to 120, `thread_group` 1,248 to 1,440 (2 slots per chunk instead of 3) and
`process` 2,248 to 2,328, part of which may be newer main.

Not measured: ring, pty and epoll memory under a workload that fills them, peak
page use, and QEMU pool samples.

Adopted: Linux's 64 KiB pipe size (#2320) and the storage of the new pty and
epoll features, both taken only by the programs that use them. The text growth
is the features; it is not attributed change by change.

## 2026-12-31 pull request #2931: the gem-tx fixtures

The gem-tx fixtures and their overlay script now wait for the network
capability and compare send counts with their values on entry. They are linked
only into the `kernel-gem-tx-fixture-*` test images, so the #2931 measurement
above is reused.

## Review of the GEM TX lane selection (GitHub issue #2938, reuse)

The Makefile gains the gemtxcheck recipe and two weekly board lanes. No
linked image's source or build rule changes, so the measurements above
stand.

## 2027-01-01 #51: the blocking terminal write (D7260)

Measured with `scripts/space_delta.py` against `09d4cd77c`, after the failed
RPi5 `linux_file` view. On QEMU, `kernel.elf` text grows by 1,340 bytes and
production text by 1,324. On RPi5 it shrinks by 16,020 and 16,048 bytes: the
embedded provisioning container is 17,206 bytes smaller, because each
signal-boundary program now links only what its entry reaches. RPi5 BSS grows
by 16,384 bytes on `kernel.elf` and 20,480 on production, and QEMU BSS does
not change; the only data or BSS symbol that changes is
`syscall_test_evidence`, by 16 bytes, so the rest is placement. One word per
process record keeps the count. No workload was run, no image was booted for
measurement, and riscv32 image sizes were not measured.

Assessment: adopted. A blocking write that returns short drops console output.

## 2027-01-01 #2939: one record lookup when a switch publishes (D7406)

Measured with `scripts/space_delta.py` against `aa4d8b08e`. Text grows by 284
bytes on `kernel.elf` and on the production image, on QEMU and on RPi5. Data,
BSS, `usable_ram_start` and the sizes of all data, BSS and read-only symbols
do not change. No workload was run, no image was booted for the size
comparison, and riscv32 image sizes were not measured.

Assessment: adopted. A switch takes 3 process pool lock holds where it took 22.

## 2027-01-01 #2958: borrow summaries of a recursive cycle

Measured with `scripts/space_delta.py` against `aa4d8b08e`. The change is in the
compiler's borrow check only. Both arm64 `kernel-production.elf` images are
byte-identical to the base's, and `kernel.elf` text, data, BSS and
`usable_ram_start` do not change. No workload was run, no image was booted for
measurement, and riscv32 image sizes were not measured.

Assessment: adopted. No storage or allocation behavior changes.

## 2026-12-28 #2135 slice 1: the process parts under the run lock (linked images)

Against df1579157 (the m2-2135-form head), `scripts/space_delta.py`. The run
lock parts of a process record are `guarded_by` it, and their readers for the
debugger copy with `stopped_read`. A guard is erased, and no record changes.
Production text grows from 757,516 to 757,644 bytes (QEMU) and from 4,227,180
to 4,227,332 (RPi5); test text from 1,008,140 to 1,008,268 and from 4,478,596
to 4,478,756. The diagnostic record now zeroes the command line before the
caller copies it, and fork copies the line, the name and the session element by
element under the lock, where it copied two slices. Data, BSS and
`usable_ram_start` do not change, no data, BSS or read-only data symbol changes
size, and the kernel memory map check passes. The deepest paths stay at 7104
bytes (QEMU main.o), 7008 (RPi5) and 8768 (RPi5 debug). The QEMU compile
allocates 1,053,564,467 words of a 1,100 million budget. riscv32 images not
measured. No pool, allocation class or lifetime changes. It was not run on a
board, and the time of a fork was not measured. Adopted.

## 2026-12-28 #2135: the borrow list marks slices inside values (linked images)

Against bd55ec76c (slice 1), `scripts/space_delta.py`. The borrow check of the
compiler refuses more programs; it takes no part in code generation. Test and
production images of QEMU and RPi5 have the same text, data and BSS sizes,
`usable_ram_start` is unchanged, and both production images are identical byte
for byte. Not run on a board.

## 2026-12-31 #2135 slices 1, 2 and 2b rebased on main 460dd28f7 (linked images)

`scripts/space_delta.py origin/main`, both arm64 kernels. Production text grows
184 bytes on QEMU and 216 on RPi5; test text 200 and 216 bytes. Data, BSS,
`usable_ram_start` and every data and read-only data symbol are unchanged, and
no pool, slot, header, allocation class or retained page is added. A fork now
copies the command line element by element under the run lock; its time was not
measured. riscv32 and AMD64 image sizes were not measured. Adopted.

## 2026-12-31 #2135 slice 3: the reservation, rebased on slices 1 to 2b (linked images)

`scripts/space_delta.py` against the rebased slice 2b head, both arm64
kernels. Production text grows 112 bytes on QEMU and 144 on RPi5; test text
falls 220 and 180 bytes. Data, BSS, `usable_ram_start` and every data and
read-only data symbol are unchanged; the reservation has no size and nothing
that allocates is added. riscv32 and AMD64 image sizes were not measured.
Adopted.

## 2027-01-01 #2135: slices 1 to 3 on main with the #2958 and #2939 changes (linked images)

Measured with `scripts/space_delta.py` against `d77df69de`. `kernel.elf` text
grows by 84 bytes on QEMU and 132 on RPi5, and production text by 320 and 384
bytes. Data, BSS and `usable_ram_start` do not change, and no data or read-only
symbol changes size. The production image bytes differ from the base's. The
time accounting of #2939 now reads and writes its guarded fields in place. No
workload was run, no image was booted for measurement, riscv32 image sizes and
the time of a fork were not measured.

Assessment: adopted. No storage or allocation behavior changes.

## 2027-01-01 #2596, #2831, #2564: borrow rules over the #2135 slices on d77df69de (linked images)

Measured with `scripts/space_delta.py` against `0343b68db`, the #2135 slices.
`kernel.elf` and production text grow by 32 bytes on QEMU and on RPi5. Data,
BSS and `usable_ram_start` do not change, and no data or read-only symbol
changes size. The production image bytes differ from the base's. No workload
was run, no image was booted for measurement, and riscv32 image sizes were not
measured.

Assessment: adopted. No storage or allocation behavior changes.

## 2026-12-28 #2671: the AMD64 boot image, running

The last review named the first AMD64 boot that runs as a trigger.
`make amd64-boot-qemu` now runs the image under QEMU 8.2.2 and OVMF
(`-m 256`, one CPU), and the image is byte-identical to the one reviewed
above. Read from the guest through the monitor after the deliberate fault and
after the report of the second trap:

| Storage | Reserved | Used |
| --- | --- | --- |
| kernel page table pool | 64 pages | 4 pages |
| boot stack | 128 KiB | 2472 bytes |
| NMI stack, one report | 16 KiB | 384 bytes |
| double fault stack, one report | 16 KiB | 384 bytes |

A stack figure is the distance from the top to the lowest byte that is not
zero, so it is a lower bound; the boot stack's includes the firmware's
`GetMemoryMap` and `ExitBootServices`.

Assessment: adopted. The pool and the stacks are far larger than this boot
needs. Device mappings and a page allocator are not there yet, and both change
what the pool and the boot stack are for, so no size is changed now. No
production object changes: the sources differ from the last review in comments
and in one make target.

## 2026-12-28 #2699: the AMD64 timer and clock

The last review named the first AMD64 device mapping or timer interrupt as a
trigger; this is both. The boot image now maps the local APIC's page, measures
the TSC and the APIC timer against the PIT, and counts one second of ticks.
`llvm-size` of `kernel/build/amd64/kernel.elf` against the boot image of the
last review, and a read of the running guest through the monitor (QEMU 8.2.2
TCG, OVMF, `-m 256`, one CPU) after the deliberate fault and an injected NMI:

| Storage | Before | Now |
| --- | --- | --- |
| text | 16 KiB | 20 KiB |
| read-only data | 4 KiB | 4 KiB |
| BSS | 663552 bytes | 663552 bytes |
| `takibi.efi` | 24576 bytes | 28672 bytes |
| kernel page table pool, of 64 pages | 4 pages | 6 pages |
| boot stack used, of 128 KiB | 2472 bytes | 2472 bytes |
| NMI stack used, of 16 KiB | 384 bytes | 384 bytes |

The two pages of page tables are the directory and the table for the APIC's
address, which shares only the two upper levels with the image. The timer
interrupt is taken on the boot stack and does not deepen its high-water mark,
which the firmware calls still set. The double fault stack was not measured
again.

Assessment: adopted. The APIC's page is at the address a PC gives it, so the
two table pages are the price of one far mapping; the next device mappings
can share the directory. No size is changed before AMD64 has a page
allocator. No arm64 or riscv source changes.

## 2026-12-28 #2710: the AMD64 system call entry (reuse)

Evidence is reused from the reviews of #2699 and before: the issue adds no
storage and no allocation. It was checked against `bce6e15cc`, the commit it
starts on.

- `python3 scripts/space_delta.py bce6e15cc`: both arm64 production images
  (`kernel-production.elf`, QEMU and RPi5) are byte-identical, and text, data,
  BSS and `usable_ram_start` of both `kernel.elf` are unchanged.
- The loaded bytes of the AMD64 boot image (`llvm-objcopy -O binary` of
  `kernel/build/amd64/kernel.elf`) are identical: 24576 bytes of text and
  663552 bytes of BSS on both sides, although the compiler's AMD64 exception
  entry lowering was split in two functions.
- `kernel/arch/amd64/kernel/syscall.tkb` is linked by no kernel. Its slot is
  two words for each CPU when a kernel declares one.

Assessment: nothing to adopt. A kernel that takes system calls will add the
slot, one entry of code and a kernel stack for each thread; that is measured
when AMD64 has a context switch.

## 2026-12-28 #2796, #2672: the UEFI reader and the ACPI table walk

Reused evidence. `kernel/boot/uefi.tkb` and `kernel/boot/acpi_walk.tkb` are
new neutral files that only `linux_user` compiles: no kernel image links them,
and `kernel/boot/acpi.tkb`, which gained one refusal value, is in none either.
`kernel/build/amd64/takibi.efi` is byte-identical to the image of the two
reviews above (sha256 b9ba63f17fec...), and no arm64 or riscv32 image
compiles a changed file. No storage, allocation class or workload changed.
The next review with a measurement is the one that links these files into the
AMD64 image.

## AMD64 interrupt line declarations review (#2788)

Measured 2026-12-28 against the base f68202d8a: every arm64 kernel image built
at the base and at the change in the same worktree path (kernelbuild-images,
kernelbuild-dma-qemu, kernelbuild-invariant-qemu), and every object and image
under `kernel/build` compared by sha256. All 202 are identical, the production
and test images, their debug forms and the race-window images among them:
declarations without a body generate no code. riscv32 images were not measured;
no riscv32 target names these files. No pool, stack, allocation class or
lifetime changes. Adopted.

## AMD64 I/O APIC lock review (#2787)

Measured 2026-12-28 against the base c38fbf3e1: every arm64 kernel image built
at the base and at the change in the same worktree path (kernelbuild-images,
kernelbuild-dma-qemu, kernelbuild-invariant-qemu), and every object and image
under `kernel/build` compared by sha256. All 202 are identical: no arm64 root
names the changed files. No AMD64 kernel image exists. In the AMD64 object of
the virtio-pci host program, `irq_line_ioapics` holds 272 bytes of BSS: the
table of up to eight controllers and the 8-byte lock, the size of the
once-written cell that it replaces (the #2763 review). riscv32 images were not
measured; no riscv32 target names these files. No pool, stack, allocation class
or lifetime changes. Adopted.

## 2026-12-28 #2772: neutral messages without arm64 words (linked images)

Against 7c0c1cf3d, scripts/space_delta.py. Neutral lines say `user` and
`kernel`, and the architecture supplies the two register names of the boot
refusals. Text grows by 232 bytes in the test images and 184 bytes in the
production images, QEMU and RPi5 alike; the production image files grow by 56
bytes. Data and BSS keep their sizes, no data, BSS or read-only data symbol
changes size, and usable_ram_start does not move. riscv32 images not measured.
No pool, stack, allocation class or lifetime changes. Adopted.

## 2026-12-28 #2796, #2672: the AMD64 boot image reads the firmware's data

The entry above named the link of these files as the next measurement.
`make amd64-boot-image` now links the UEFI reader, the ACPI table walk and
`arch/amd64/boot/firmware.tkb`. `kernel/build/amd64/takibi.efi` grows from
24576 to 36864 bytes. `llvm-size` of `kernel.elf`: text 16 to 28 KiB,
read-only data 4 KiB as before, BSS 648 KiB as before (the 64 KiB memory map
buffer moved from `efi_entry.S` into a Takibi global). The image range that
the kernel reserves grows from 672 to 684 KiB.

Read from the running guest after the deliberate fault (QEMU 8.2.2, OVMF,
`-m 256`, one CPU and four CPUs), by the method of the running boot's review:

| Storage | Reserved | Used before | Used now |
| --- | --- | --- | --- |
| kernel page table pool | 64 pages | 4 pages | 4 pages |
| boot stack | 128 KiB | 2472 bytes | 4432 bytes |
| NMI stack, one report | 16 KiB | 384 bytes | 384 bytes |

The largest frames are `amd64_report_command_line` (2080 bytes: the 2048-byte
command line) and `amd64_boot_main` (1848 bytes: the memory map and the
hardware and ACPI facts).

Assessment: adopted. The frames end with the boot stack. The command line and
the facts get a home when something takes them, and nothing is returned before
AMD64 has a page allocator. No arm64 or riscv32 image compiles a changed file.

## 2026-12-28 #51: the join of the AMD64 lines (linked images)

Joined on the line of the nine branches: #2671's running boot image, #2699,
#2710, #2672 with #2796, #2788, #2787, #2785 and #2772. Linked kernels
against origin/main de18f04df, `scripts/space_delta.py`; the figures include
the join of nine reviewed above. Production text: QEMU 754,200 to 761,172
bytes (+6,972) and RPi5 4,223,328 to 4,233,948 (+10,620). Test text: QEMU
999,716 to 1,008,296 (+8,580) and RPi5 4,469,692 to 4,481,944 (+12,252).
Against the join of nine that is +184 production and +232 test bytes on each
arm64 machine. Production data and QEMU's BSS are the same, RPi5's BSS span
is 8,192 bytes shorter, and usable_ram_start does not move. The deepest
static stack path of the arm64 test kernels is 7,184 bytes on QEMU and 7,088
on RPi5, unchanged. No pool, slot, header or allocation class changes on an
arm64 image. riscv32 image sizes were not measured.

The AMD64 image does not pass two of its space checks on this line: the frame
of `amd64_report_command_line` is 2,112 bytes against the ceiling of 2,048,
and the deepest static stack path is 4,544 bytes against a row of 544, on a
boot stack of 128 KiB. Both come from #2672's firmware read (D7152).

Adopted for the arm64 images. The AMD64 frame and stack path are not adopted:
they wait for the maintainer's decision.

## 2026-12-28 #2803: the AMD64 leaves that neutral code takes (objects)

The barrier, interrupt mask, invariant stop, 64-bit counter and process stack
slots of AMD64, with the counter's code shared with AArch64 and the slot
allocator's with riscv32, against 4a6a44576. AMD64 boot object, `llvm-size`:
text 37,286 and BSS 336,196 bytes, both unchanged (no AMD64 kernel links the
new files). The arm64 QEMU kernel object's disassembly is unchanged. riscv32
core objects: text +76 bytes in each of the kernel, production and slides
builds, for one out-of-line copy of the inline `stack_slot_offset`; data and
BSS unchanged. No pool, slot, header or allocation class changes. A linked
AMD64 kernel that takes the stack slots will add one bit per slot and a count,
as riscv32 has. No workload was run.

Adopted.

## 2026-12-28 #2700: the AMD64 event wait

The boot image gains `interrupt_wait` and `interrupt_notify` and checks them
with a one-shot timer. `llvm-size` of `kernel/build/amd64/kernel.elf` against
the boot image of the last review, and `llvm-nm` for the new objects:

| Storage | Before | Now |
| --- | --- | --- |
| text | 20 KiB | 20 KiB |
| read-only data | 4 KiB | 4 KiB |
| BSS | 663552 bytes | 663552 bytes |
| `takibi.efi` | 28672 bytes | 28672 bytes |

Text and BSS are rounded to pages; the new state is two words
(`amd64_event_pending`, `amd64_tick_count`), and the wait and the notify are 38
and 21 bytes of text. No page is mapped that was not, so the page table pool
is unchanged. The stack depths were not read again.
`scripts/space_delta.py bce6e15cc` finds the arm64 kernels the same size and
both production images byte-identical.

Assessment: adopted. No size is changed before AMD64 has a page allocator.

## 2026-12-28 #2701: PCI configuration space, BARs and MSI-X in the AMD64 image

The AMD64 boot image against its base d3b17f457 (llvm-size-20 of
`kernel/build/amd64/kernel.elf`): text 36,864 to 49,152 bytes (+12,288), data
0, BSS 663,552 to 716,800 (+53,248); `takibi.efi` 40,960 to 53,248 bytes. Of
the BSS, the device space is 45,056 bytes (one page directory and 8 leaf
tables, 16 MiB of BARs in 4 KiB pages), the scan's list 3,600 bytes (48 functions), one function's
resources 976 bytes and the configuration windows 256. Mapping the q35
window takes 128 of the directory's 512 entries and no leaf table.

The deepest static stack path through the new code is `amd64_boot_main` with
the PCI report, 3,216 bytes on the 128 KiB boot stack. The image's deepest
path is still the base's command line path (4,544 bytes), which fails the
image's frame and stack depth checks on the base and here; without it the
base is 2,624 bytes deep against a row of 544, so this growth does not fit
the row either.

No arm64 image compiles a changed file (no symbol of one in either
`main.o.facts`), and riscv32 compiles none.

Assessment: the static storage is adopted: nothing is returned to a page
allocator before AMD64 has one, and the image has none. The stack row and the
base's frame wait for the maintainer.

## 2026-12-28 the second join of the AMD64 branches

The branches of #2803, #2761, #2711, #2700 and #2701 on one line, against
their common base d3b17f457. No workload was run.

`scripts/space_delta.py d3b17f457`: text, data, BSS and `usable_ram_start` of
both arm64 kernels are unchanged, no data, BSS or read-only data symbol
changes size, and both production images are byte-identical.

The AMD64 boot image (`llvm-size-20` of its `kernel.elf`): text 36,864 to
53,248 bytes, data 0, BSS 663,552 to 716,800, and `takibi.efi` 40,960 to
57,344 bytes. The base figures are the #2701 review's. All of the BSS is that
review's; its 12,288 bytes of text are part of the 16,384, and the event wait
and the exception entry take the other page. The image compiles only with the
two items of #2701 that wait for the maintainer, given on the make command
line. Its frame ceiling and stack depth checks fail with the base's figures.
The riscv32 images were not built for size again (the #2803 review).

Assessment: adopted, as each branch's review says. The stack row and the
frame of the command line buffer wait for the maintainer (#2672).

## 2026-12-28 #2672, #2701, #2803, #2711: the items the joined AMD64 line waited for

The command line in pieces, the narrow entry names, `cpu_id` and ring 3's
selectors, against the second join (1b1bdb0c4). No workload was run.

No arm64 image compiles a changed file: none of the changed `.tkb` files has
a signature in either kernel's facts.

The AMD64 boot image (`llvm-size-20 -A` and `llvm-nm-20 -S` of its
`kernel.elf`, both built with the frame and stack checks' failure ignored):
the text, rodata and BSS sections are unchanged (45,056, 8,192 and 716,800
bytes), the text symbols grow by 180 bytes, and the GDT by 16 bytes (64 to
80), inside the same pages. The boot stack no longer holds the 2,048-byte
command line: the deepest static path is 3,216 bytes, where the join's was
4,544. `cpu_id`'s 256 bytes of CPU blocks are in the entry test image alone:
the boot image does not compile `boot/cpu.tkb`.

Assessment: adopted. The stack depth row (288 + 256 bytes) still refuses the
image: `amd64_boot_main`'s own frame is 2,016 bytes, of which the memory map,
the hardware description and the platform record are 1,832. It waits for the
maintainer (#2672).
## 2026-12-30 the AMD64 NMI entry

Vector 2 has an entry body of its own that runs a second NMI after the first,
against a9a9f3a6d. No workload was run.

An object of one `exception_entry` declaration and a one-line `dispatch`,
compiled for `x86_64-unknown-none-elf` by the base compiler and by this one
(`llvm-size-20 -A`): `.text` 5,309 to 5,857 bytes (548 more), every other
section unchanged. No data or BSS is added. The entry's stack allocation is
that of the other IST entries, and the mark is the word they already use; the
handler runs as deep as before.

Only the AMD64 lowering of the compiler changed, and the one kernel file that
changed changed a comment, so no arm64 or riscv32 image is affected; they were
not rebuilt for size. The AMD64 boot image was not rebuilt: it has one such
declaration, and on this base it compiles only with the items that wait for
the maintainer.

Assessment: adopted, as the cost of not losing or nesting an NMI.

## 2026-12-28 #2809: planted controls of the AMD64 event wait cases

The one production source that changes is the Makefile: the recipe of
`amd64-boot-qemu` passes the image's compile command to the runner, which
builds its planted images in a temporary directory. No kernel or compiler
source changes, so every image is the reviewed one, and the previous
measurement is reused. No workload was run.

Assessment: adopted. No storage, allocation class or image changes.

## 2026-12-28 #2803: physical addresses have a type, PhysAddr

Against `32aae09ba` (`scripts/space_delta.py`): data, BSS and
`usable_ram_start` of both arm64 kernels do not move, and no data, BSS or
read-only data symbol changes size. Text of `kernel.elf` changes by +4 bytes
on QEMU and -4 on RPi5, and of `kernel-production.elf` by -4 and +4; the
production images are not byte for byte the same (32 bytes differ on QEMU,
982 on RPi5). The AMD64 boot object keeps text 55,365, data 0 and BSS
386,140 bytes (`llvm-size` of the object that the compile command of the
Makefile gives; the image still fails its stack depth row, as at the base).
No storage, allocation class or feature is added. No workload was run.

## 2026-12-30 #2803: the AMD64 direct map, process root and stack window

Against `8ef5256a4`. No workload was run.

The AMD64 boot object (`llvm-size` of the object that the compile command of
the Makefile gives, both sides; the image still fails its stack depth row, as
at the base): text grows from 55,365 to 56,521 bytes (+1,156), data stays 0
and BSS 386,140 bytes. The direct map takes its tables from the 64 static
pages of the boot tables, so no storage is added: one page directory pointer
table, a page directory for each GiB of RAM, a leaf table where a region of the
memory map begins or ends off a 2 MiB boundary, and two pages above the
process stack window. A map that needs more than the 64 pages stops the boot.
A stack window leaf table will take one allocator page for 64 stack slots, and
a process root the same three pages as before; no kernel links either yet.

Neither arm64 kernel compiles a changed `.tkb` file. The Makefile's change is
one AMD64 entry of the unused-check exemptions.

Assessment: reuse of the arm64 figures; the AMD64 text growth is adopted. The
stack depth row waits for the maintainer (#2672).

## 2026-12-28 #2812: the AMD64 device mapping's reservations

Against `3d33f0006`, `llvm-size-20 -A` and `llvm-nm-20 -S` of the AMD64 boot
image's `kernel.elf`. No workload was run. No arm64 or riscv image compiles a
changed file.

The text, rodata and BSS sections are unchanged (45,056, 8,192 and 716,800
bytes). The text symbols grow by 599 bytes and the read-only symbols by 24,
inside the same pages. The device space's one object keeps its 45,056 bytes:
the reservation list grows from 20 to 23 entries inside its last page. The
deepest static boot stack path is unchanged (3,216 bytes).

Assessment: adopted. It refuses mappings; nothing new is retained at run time.

## 2026-12-28 #2835: every FADT register in memory is reserved

Against `1b69fcd74`, `llvm-size-20 -A` and `llvm-nm-20 -S` of the AMD64 boot
image's `kernel.elf`, both built by the same compiler. No workload was run. No
arm64 or riscv image compiles a changed file.

The text, rodata and BSS sections are unchanged (45,056, 8,192 and 716,800
bytes). Inside the same pages the text symbols grow by 797 bytes, the
read-only symbols by 80 and the BSS symbols by 312: the ACPI platform record
leaves the boot stack for a 304-byte region backing and its 8-byte claim word.
The device space's one object keeps its 45,056 bytes: the reservation list
grows from 23 to 31 entries inside its last page. `amd64_boot_main`'s frame
goes from 2,016 to 1,872 bytes and the deepest static boot stack path from
3,216 to 3,072 bytes.

Assessment: adopted. The record does not fit the frame (32 bytes were left).
It stays allocated after boot, as the rest of the image does.

## 2026-12-30 #2837: an I/O APIC's registers are asked for by their driver

Against `a509c3039`, `llvm-size-20 -A` and `llvm-nm-20 -S` of the AMD64 boot
image's `kernel.elf`, both built by the same compiler sources. No workload was
run. No arm64 or riscv image compiles a changed file.

The text, rodata and BSS section sizes are unchanged. Inside the same pages the
text symbols grow by 85 bytes. The device space's one object is unchanged: the
request's kind is a parameter, and nothing new is stored. The deepest static
boot stack path goes from 3,072 to 3,104 bytes.

Assessment: adopted. It refuses a mapping; nothing new is retained at run time.

## 2026-12-30 #2673: the virtio-pci capabilities in a module of their own

Against 3d33f0006. The changed production sources are
`kernel/drivers/virtio_pci_capability.tkb` (new),
`kernel/drivers/virtio_pci_transport.tkb` and linux_user rules and a comment
of the Makefile. No arm64 or riscv32 kernel compiles the two driver files:
the one `use` of the transport in the kernel tree is AMD64's
`virtio_bus.tkb`, and no AMD64 image compiles that. No image was built for
this review and no workload was run.

A device's state on the future x86 image grows by the size of a notify
structure's two bounds. Nothing else is added: no record, pool, stack or
allocation class.

Assessment: adopted. Reuse of the last measurement.

## 2026-12-30 #2673: the AMD64 narrow device accesses

The AMD64 boot image against 3d33f0006, compiled with the same compiler:
`llvm-size-20 -A` of `kernel.elf`. `.text` (45,056 bytes), `.rodata` (8,192),
`.data` (0) and `.bss` (716,800) are unchanged; the two new handles, one
pointer each, and the four accesses with their helpers fit inside the pages
already used. The boot stack depth is 3,216 bytes, within its row. No arm64
image compiles a changed `.tkb` file; no arm64 image size was measured. The
image was not booted.

Assessment: adopted.

## 2026-12-30 #51: the AMD64 branches joined onto the nine

Against 4a80db0bb (`join-nine-3`), with `scripts/space_delta.py`. Both arm64
`kernel.elf` text sizes grow by 228 bytes. Production text grows 180 bytes on
QEMU and 188 on RPi5, and both production images differ byte for byte. Data,
BSS, the end of the usable RAM reservation and every data and read-only data
symbol are unchanged. The arm64 release boot stack depths are unchanged
(7,184 and 7,088 bytes, 80 left in each budget) and the fixture image keeps
132 free blocks over a floor of 128. On AMD64 the boot image's stack depth is
3,104 bytes, 368 below its row, and `amd64_boot_main`'s frame is 1,872 bytes.
No workload was run and riscv32 image sizes were not measured. The reviews of
the joined branches above measured each change on its own base.

Assessment: adopted. No new record, pool, stack or allocation class in an
arm64 image.
## 2026-12-30 #2803: the AMD64 boot image runs under a process root

Against `79f2bde5f`. No workload was run.

The AMD64 boot object (`llvm-size` of the object that the compile command of
the Makefile gives, both sides): text grows from 56,521 to 77,503 bytes
(+20,982), data stays 0 and BSS grows from 386,140 to 398,444 bytes
(+12,304). The text is the typed table layer and what it brings, linked for
the first time, and `tlb.o` adds 11 bytes. The BSS is the first process root,
three pages in a region of the boot image, the published kernel root and the
region's claimed word. The page allocator does not run, so the root's pages
are static.

Neither arm64 kernel compiles a changed `.tkb` file.

Assessment: the AMD64 growth is adopted. The three pages go when the page
allocator gives a process its root.

## 2026-12-31 #51: the AMD64 join with the process root and the IOMMU ranges

Against main `76cae8aaf`, with `scripts/space_delta.py`. Both arm64
`kernel.elf` text sizes grow by 228 bytes. Production text grows 180 bytes on
QEMU and 188 on RPi5, and both production images differ byte for byte. Data,
BSS, the end of the usable RAM reservation and every data and read-only data
symbol are unchanged. On AMD64 the boot object is 82,566 bytes of text, no data
and 399,052 bytes of BSS; the reservation of the IOMMU registers (#2836) is
1,548 bytes of that text and 280 of that BSS. The boot image's stack depth
stays 3,104 bytes, 368 below its row, and `amd64_boot_main`'s frame stays 1,872
bytes. The arm64 stack depth rows hold. No workload was run, no image was
booted and riscv32 image sizes were not measured.

Assessment: adopted. No new record, pool, stack or allocation class in an
arm64 image. The AMD64 additions are the static table of the process root,
measured above under #2803, and the table of reserved device ranges.

## 2026-12-31 #51: the unlink of an arm64 leaf table without a call

`mmu_user_leaf_remove` of arm64 writes the identity conversion itself instead
of calling `phys_to_kernel`, which an optimized image inlines and a debug
image kept as a call. `llvm-size` of both arm64 `kernel.elf` and
`kernel-production.elf` gives the text, data and BSS of the section above, so
its figures against main `76cae8aaf` stand. The images were not compared byte
for byte, and no workload was run.

Assessment: adopted. No record, pool, stack or allocation class changes.

## 2026-12-31 #2836: a comment on the unread ACPI tables

`kernel/arch/amd64/mm/device_space.tkb` says in a comment that the further
tables to read are decided from the target's own. No code changes, so the
figures of the two sections above stand.

Assessment: adopted.

## 2026-12-31 #51: the AMD64 join on main 8a7edc7b

Measured again after the rebase, against main `8a7edc7b8` with
`scripts/space_delta.py`. Both arm64 `kernel.elf` text sizes grow by 236 bytes.
Production text grows 180 bytes on QEMU and on RPi5, and both production images
differ byte for byte. Data, BSS, the end of the usable RAM reservation and
every data and read-only data symbol are unchanged. The AMD64 boot object is
still 82,566 bytes of text and 399,052 of BSS, its stack depth 3,104 bytes with
368 left, and its largest frame 1,872 bytes. No workload was run, no image was
booted for measurement and riscv32 image sizes were not measured.

Assessment: adopted. No new record, pool, stack or allocation class in an
arm64 image.

## 2026-12-31 #2671: the AMD64 boot stacks come first in the writable segment

`kernel/arch/amd64/boot/link.ld` places the boot stacks at the start of the
writable segment, so that only read-only data lies below the first guard. They
share an output section with `.data`, so they are zeros in the image file: by
the measurement of that change, the file grows from 102,400 to 278,528 bytes.
The stacks have the same size in memory as before, and no object file changes.
No arm64 source changes.

Assessment: adopted. 176 KiB more in the boot image file on the ESP buys a
double fault, not a write into data, when the boot stack overflows.

## 2026-12-31 #51: the AMD64 join on main 460dd28f

Measured again after the rebase, against main `460dd28f7` with
`scripts/space_delta.py`. `kernel.elf` text grows by 236 bytes on QEMU and 228
on RPi5. Production text grows 164 bytes on QEMU and 180 on RPi5, and both
production images differ byte for byte. Data, BSS, the end of the usable RAM
reservation and every data and read-only data symbol are unchanged. The AMD64
boot object is still 82,566 bytes of text and 399,052 of BSS. The test-only
text of each arm64 production comparison is 8 bytes over main's ceiling, which
`scripts/test_production_delta.tsv` now states. No workload was run, no image
was booted for measurement and riscv32 image sizes were not measured.

Assessment: adopted. No new record, pool, stack or allocation class in an
arm64 image.

## 2027-01-01 #51: the AMD64 join on main aa4d8b08e

Measured again with `scripts/space_delta.py` against main `aa4d8b08e`, with
the plain load of the published kernel root (#2911) on the branch.
`kernel.elf` text grows by 236 bytes on QEMU and on RPi5. Production text grows
164 bytes on QEMU and 180 on RPi5, and both production images differ byte for
byte. Data, BSS, the end of the usable RAM reservation and every data and
read-only data symbol are unchanged. The AMD64 boot object is 82,609 bytes of
text and 399,052 of BSS. The test-only text of both arm64 images is within the
ceilings of `scripts/test_production_delta.tsv` (173,032 of 173,260 on QEMU,
172,300 of 172,550 on RPi5), which the branch does not change. No workload was
run, no image was booted for measurement and riscv32 image sizes were not
measured.

Assessment: adopted. No new record, pool, stack or allocation class in an
arm64 image.

## 2027-01-01 #51: the AMD64 join on main d77df69d

Measured again after the rebase, against main `d77df69de` with
`scripts/space_delta.py`. The differences are those of the section above:
`kernel.elf` text grows by 236 bytes on QEMU and on RPi5, production text by
164 and 180, and data, BSS, the end of the usable RAM reservation and every
data and read-only data symbol are unchanged. The AMD64 boot object is 82,609
bytes of text and 399,052 of BSS. No workload was run, no image was booted for
measurement and riscv32 image sizes were not measured.

Assessment: adopted. No new record, pool, stack or allocation class in an
arm64 image.

## 2027-01-01 #51: the AMD64 join on main 53e0dfa2

Measured again after the rebase, against main `53e0dfa20` with
`scripts/space_delta.py`. `kernel.elf` text grows by 236 bytes on QEMU and on
RPi5, as before. Production text grows 172 bytes on QEMU and 188 on RPi5,
8 bytes more than on main `d77df69de`. Four text symbols of the production
images differ in size, by 108 bytes in total on QEMU and 112 on RPi5:
`kernel_cache_geometry_require`, `user_access_pan_absent_name`,
`cache_geometry_type_name` and `kernel_pan_require`. Data, BSS, the end of the
usable RAM reservation and every data and read-only data symbol are unchanged.
The AMD64 boot object is 82,609 bytes of text and 399,052 of BSS. No workload
was run, no image was booted for measurement and riscv32 image sizes were not
measured.

Assessment: adopted. No new record, pool, stack or allocation class in an
arm64 image.

## AMD64 CR4.OSXSAVE cleared at boot (2027-01-01)

Reused evidence for the arm64 and riscv32 images, against the record of the
AMD64 join (`f9e2a109a`, #2710). The one production source that changes is
`kernel/arch/amd64/kernel/cpu_control.tkb`, which of the linked kernels only
the AMD64 boot object lists among its dependencies (each `main.o.facts/deps.d`
under the QEMU, RPi5 and AMD64 builds). That object was built with the old and
the new file and read with llvm-size: text grows from 82,609 to 82,625 bytes,
data stays 0 and BSS stays 399,052. No storage is declared, no page is
reserved and no allocation changes. No workload was run. The FXSAVE area of
the same issue adds storage per task and needs its own measurement.

## 2027-01-01 #2870: virtio-pci refusals name their check

Incremental review on the AMD64 join; the 2027-01-01 measurement above is
reused. `kernel/drivers/virtio_pci_capability.tkb` and
`virtio_pci_transport.tkb` change the values that attach returns. No kernel
image compiles them: arm64 reaches the MMIO transport through
`kernel/arch/arm64/kernel/virtio_bus.tkb`, and the AMD64 boot image uses no
virtio file. Nothing was measured. On a future x86 image the change adds no
global: four more one-byte fields in a layout that lives on the attach's stack,
and none of that is measured until a kernel holds the transport.

Assessment: reuse. No new record, pool, stack or allocation class.

## The mapping bound of fork, pull request #2970 (2027-01-01)

Reused evidence, no new measurement. The bound of a page's mapping count is
now one static word that only grows (`address_space_most`) instead of a count
read from the backing pool for each page. No allocation, pool record or page
accounting changes.

## Descriptor lookups in one hold, pull request #2983 (2027-01-01)

Reused evidence, no new measurement. The lookups pin the open file while they
hold the descriptor table instead of after. No record, allocation or page
accounting changes; the changed probe frees each eventfd that it makes.

## The canary's app script, pull request #2968 (2027-01-01)

Reused evidence, no new measurement. The root Makefile gains one prerequisite
of the CPython canary image; no kernel source changes.

## 2027-01-01 #2135 S2: the ext2 file position fields under their pool's lock (linked images)

Measured with `scripts/space_delta.py` against `6b57dd2cd`. The clause is a
compiler check only. Both arm64 production images are byte-identical to the
base's, and the text, data and BSS of `kernel.elf` are unchanged.

Assessment: adopted. No storage or allocation behavior changes.

## 2027-01-01 #2135 S2: the ext2 inode record fields under their pool's lock (linked images)

Measured with `scripts/space_delta.py` against the parent commit. Text, data,
BSS and `usable_ram_start` of `kernel.elf` and of the production images do not
change, and no data or read-only symbol changes size. The production image
bytes differ. In the QEMU object two functions change:
`ext2_inode_reference_add` and `ext2_inode_ofd_get_with`, because the former
now takes the pool guard in two argument registers (23 instructions for 22, 72
for 70). No workload was run, no image was booted for measurement, and riscv32
image sizes were not measured.

Assessment: adopted. No storage or allocation behavior changes.

## 2027-01-01 #2135 S2: the address space backing and socket name fields under their locks (linked images)

Measured with `scripts/space_delta.py` against 7ed106a33. The text of the QEMU
`kernel.elf` and `kernel-production.elf` grows by 56 bytes and that of the RPi5
images by 40 bytes. Data, BSS and `usable_ram_start` do not change, and no data
or read-only symbol changes size. The production image bytes differ. The growth
is expected from the one new lock hold in each of `unified_socket_create` and
`unified_socket_accepted`; the functions were not compared one by one. No
workload was run, no image was booted for measurement, the added hold was not
timed and riscv32 image sizes were not measured.

Assessment: adopted. No storage or allocation behavior changes.

## 2027-01-01 #2935, #2934: one word of parent state, and the profile mode in its own file (linked images)

Measured with `scripts/space_delta.py` against the branch's base, `a0881707a`.
The text of `kernel.elf` grows by 428 bytes on QEMU and 460 bytes on RPi5; that
of `kernel-production.elf` by 428 and 492 bytes. Data and `usable_ram_start` do
not change. BSS does not change, except that the RPi5 production image's is
8,192 bytes smaller; no data or read-only symbol of `kernel.elf` changes size.
The growth was not attributed function by function. The two words of parent
state become one byte and one word, so by the layout rules the record keeps its
size; that was read from the declaration, not measured. No workload was run, no
image was booted for measurement, the added compare-and-swaps were not timed and
riscv32 image sizes were not measured.

Assessment: adopted. No new record, pool, stack or allocation class.

## 2027-01-01 #2936: wait4's known-child question in its own function (linked images)

Measured with `scripts/space_delta.py` against the branch's base, `62aabda6e`.
The text of `kernel.elf` and of `kernel-production.elf` grows by 56 bytes on
QEMU and on RPi5. Data, BSS and `usable_ram_start` do not change, and no data or
read-only symbol of `kernel.elf` changes size. The growth was not attributed
function by function. No workload was run, no image was booted for measurement
and riscv32 image sizes were not measured.

Assessment: adopted. No storage or allocation behavior changes.

## 2027-01-02 #2261: the retain count is private again

Reused evidence, no new measurement. A visibility keyword and the body of a
`#[test_only]` probe change; no storage or allocation behavior does.
