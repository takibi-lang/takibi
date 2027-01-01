# Litmus tests for the kernel's memory ordering (GitHub issue #645)

`make litmuscheck` (a prerequisite of `make modelcheck`, so in allcheck and
CI's cicheck) runs herd7 over every test against expected.txt, then ties the
fixed tests to the RPi5 kernel object through emitted_map.txt
(scripts/run_litmus_checks.py). herd7 comes from opam in the devcontainer (herdtools7, pinned in
.devcontainer/devcontainer.json); CI builds it once with
scripts/build_herd7.sh, outside the checkout, and caches it.
scripts/check_herdtools_pin.py keeps the two pins equal. A pass is bounded evidence: the
architecture's model says the two-thread shape is forbidden, and the lint says the
named functions use those instructions; it does not prove the Takibi code
has no other ordering dependency.

Each test is the two-thread shape of one ordering claim of the kernel log
ring in kernel/printk/log.tkb, with unfixed controls that weaken one access.
The single-writer ring's tests (LogPublish, LogReuse, #612) were removed with
that ring in #613 slice 4.

## The multi-writer ring (GitHub issue #613)

The LogRing tests are the orderings LogRing.tla assumes, written before the
ring existed against the instructions the compiler emits for the RPi5:
`atomic_word_store_release` is STLR, `atomic_word_load_acquire` LDAR, and an
acq_rel compare-exchange the LSE `CASAL` (the kernel object holds CASAL and
CASA, no LDAXR/STLXR loops). Values: state 1 = (s, Reserved), 2 = (s,
Committed), 3 = (s+N, Reserved).

| Test | P0 | P1 | Forbidden outcome |
|---|---|---|---|
| LogRingCommit | writer: STLR text, then CASAL commit 1 -> 2 | reader: LDAR state, then LDAR text | Committed seen, old text read |
| LogRingRecheck | overwriting writer: CASAL claim 2 -> 3, then STLR text | reader: LDAR text, then LDAR state (re-check) | new text copied, re-check still sees the old Committed |
| LogRingReserve | writer: CASAL head 0 -> 1 | writer: CASAL head 0 -> 1 | both reserve sequence 0 |
| LogRingClaim | old writer: STLR text, CASAL commit 1 -> 2 | next claimer: CASAL claim 2 -> 3, STLR text | claim sees Committed, old text lands last |

Controls: `+unfixed-writer` drops the release of the commit CAS (CAS for
CASAL) in Commit and Claim; in Recheck it drops both the claim's acquire
and the text's release (CAS and STR), because either alone forbids the
outcome -- `LogRingRecheck+plain-text` (CASAL with a plain STR, expected
Never) records that the claim's acquire alone suffices, so slice 4 may use
plain text stores after a CASAL claim. `+unfixed-reader` makes P1's first
load plain (LDR). `LogRingReserve+unfixed-loadstore` replaces the CAS with
LDAR, ADD, STLR: atomicity, not ordering, is what the head CAS gives.

Each fixed test is tied to the emitted code by emitted_map.txt (slice 4).
Every compare-swap of the ring is one helper, `kernel_log_cas`, which is
CASAL; the writer's text stores are `kernel_log_write`'s STLRs and its
commit `kernel_log_commit`'s CASAL, called in that order by
`kernel_log_retain_line` (a `callorder` row); the claim is
`kernel_log_reserve`'s; the reader is `kernel_log_snapshot_record`, whose
first slot-word load precedes its text loads (`order-first`) and whose
re-check follows them (`order-last`). run_litmus_checks.py parses the CAS
forms (a compare-swap is direction "rmw", classed CAS, CASA, CASL or CASAL by
its suffixes) and plants seven defects it must report, among them the
helper's CASAL weakened to CAS and the reader cut off before its re-check.

The text stores stay STLR although `LogRingRecheck+plain-text` shows the
claim's acquire would allow plain STR: an AtomicWord has no plain store, and
the text must stay AtomicWord because the reader's loads of it must be
acquires (`LogRingRecheck+unfixed-reader`). Using STR would need a plain
store on an atomic cell, a compiler surface this slice does not add.

## The user access window (GitHub issue #2106)

UserWindow uses herd7's page-table variant (`Variant=vmsa` in the test). P0
stores a valid descriptor over an invalid one, executes DSB ISHST, releases
a lock and reads through the descriptor; P1 takes the lock and reads through
the descriptor too. The forbidden outcome is a translation fault on either
read. The ISB before each read is the one `user_access_open` executes.

`+unfixed-none` has no ISB: both reads can fault. `+unfixed-peer` has it only
at P0, as an ISB after the descriptor store would: P1's read can still fault.
That is why the ISB is where the access begins. The model is the architecture
without FEAT_ETS2; it says nothing about how often a real core does this.
QEMU's TCG cannot show the fault. An `elsewhere` row in emitted_map.txt names
the check that ties the test to the linked kernel.

## The virtqueue rings (GitHub issues #2047 and #2484)

In VirtioAvail P0 is the driver: it stores a descriptor and a ring entry,
executes the DSB SY that ends the first clean of the generated
`VirtioAvail_virtio_avail_kick`, and stores `avail.idx`. P1 is the device, which orders its own loads. The forbidden
outcome is the new idx with the old descriptor or entry. In VirtioUsed P0 is
the device: it stores a used entry, then `used.idx`. P1 is the driver: the
generated `VirtioUsed_virtio_used_peek` loads idx, executes the barrier of its
second refresh, and copies the ring. The forbidden outcome is the new idx with
the old entry.

Each `+unfixed-driver` control removes the driver's barrier and is allowed.
The device's own barriers are what the virtio specification asks of it; the
model assumes them. QEMU's TCG on an x86-64 host shows neither defect.

VirtioAvail stands for every kick edge of a ring that the device reads while the
CPU writes it (`first <entries> last <index>`, GitHub issue #2550), because the
compiler generates one shape: clean, barriers, index, clean, barriers. A store
into such a table without an index (`_store`, xHCI's device context base address
array) has the same barrier between the entry and what the CPU writes next.

VirtioUsed stands for every `snapshot first` observation (GitHub issue
#2493), because the compiler generates one shape for all: load the first
field, barrier, invalidate, copy the element. In the RPi5 xHCI event ring
(#2492) the entry is a TRB's pointer and the idx is its Cycle bit; in the GEM
rings the idx is the descriptor's ownership or USED bit. That the device
writes the first field last is the device's rule (xHCI 1.2, 4.9.4, for the
event ring); the model assumes it. The pair has no cache: it does not show
why the barrier alone is not enough where DMA is not coherent, which is the
stale line of `kernel/models/DmaCacheVisibility.tla`.

## The generation word of a riscv32 region pool (GitHub issue #2421)

PoolGeneration is a RISC-V test, the only one here. P0 stores a generation,
executes `fence rw, w` and stores 0 to the pool's lock. P1 takes the lock with
`lr.w.aq` and `sc.w` and reads the generation with a plain load. The forbidden
outcome is the lock taken after P0 gave it back, with the old generation.
`+unfixed-unlock` has no fence and `+unfixed-lock` no acquire; both are
allowed. This is the one order that kernel/models/PoolGeneration.tla needs.
The compiler test "pool words: riscv32 lock order" ties it to the emitted code.

## The ticks that membarrier waits for (GitHub issue #2375)

P1 calls membarrier between a store to x and a load of z: it executes DMB ISH,
reads the tick count of P0's core, waits until that has moved, and executes DMB
ISH again. P0 is a thread that stores z and loads x with nothing between them
but program order, as a program that uses membarrier does, and its core counts
a tick. The forbidden outcome is that neither sees the other's store.

In MembarrierBefore the tick comes after the thread's accesses, and the barrier
before the count orders them. In MembarrierAfter it comes before them, and the
barrier after the count does. Each control drops that barrier and is allowed.
An exception entry or return is no barrier in the model or in the architecture.
A tick between the two accesses has both barriers between them.

## A store and a later load of another word on x86-64 (GitHub issue #2894)

StoreLoadAmd64 runs under herd7's x86-TSO model. Each thread makes a release
store to one word and an acquire load of the other. The forbidden outcome is
that both loads read the old value. On AArch64, STLR and a later LDAR keep
that order. x86-TSO lets a load pass an earlier plain store, so the compiler
emits XCHG for every release store and MOV for the acquire load.
`+unfixed-store` uses MOV for the store and is allowed. The compiler test
"issue #2894: every x86-64 release store is an xchg" ties the instructions to
the emitted object code. The test is the two-thread shape only; it says
nothing about which code has that shape. QEMU's TCG is not evidence of either
order.
