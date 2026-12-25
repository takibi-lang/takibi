# Kernel Memory Map

Where an address is. Both platforms side by side, because the differences
are the part worth seeing.

This document exists because two separate debugging sessions spent real
time on the question "which region is this address in": diagnosing a
kernel stack overflowing into a process's text page meant a page dump and
a guess about what a repeating 16-byte-stride pattern meant, and a
detector reporting `base=89984` on RPi5 needed two linker scripts and a
page allocator read before anyone could say "that is below the kernel
image, so it is not a stack".

Both were lookups. This is the table.

## How to trust a number here

Rows are in one of five states, and which one is always stated:

- **CHECKED (ELF)** -- read out of the linked `kernel.elf` by
  `scripts/buildcheck_kernel_memory_map.py`, which fails the build if this
  document and the build disagree. Run as part of `make kernelbuild`.
  After a change that legitimately moves the layout, refresh these rows
  with `python3 scripts/buildcheck_kernel_memory_map.py --update` -- a separate
  command on purpose, because the point of the check is that somebody
  looks at a layout change, and a document that heals itself is one nobody
  reads.
- **CHECKED (ELF offset)** -- the same, except that what is compared is the
  symbol's distance from an anchor symbol rather than its address. Used for
  the rows whose absolute address moves with every build while their shape
  does not; see "The stack block, as one shape".
- **CHECKED (ELF ceiling)** -- a bound, not a value: the build must stay
  under it. `--update` refreshes every other checked row and deliberately
  leaves this one, because it is the row whose job is to be read by a person.
- **CHECKED (const)** -- the named `const` is read out of the named `.tkb`
  file by the same script and compared.
- **HAND** -- written by a person, checked by nobody. Treat as suspect
  and verify against the file named in the row. These are the rows that
  will rot; they are marked so a reader knows which ones to distrust
  rather than distrusting the whole document.

Every row names the constant or symbol it comes from and the file that
defines it, so any row can be verified with one `grep` even where nothing
automated does it.

## Platforms at a glance

| | RPi5 | QEMU `virt` |
|---|---|---|
| Kernel load address | `0x00200000` | `0x40000000` |
| Linker script | `kernel/arch/arm64/boot/link.ld` | `kernel/arch/arm64/boot/link_qemu.ld` |
| Kernel-identity L1 block | index 0 (`KERNEL_IDENTITY_L1_INDEX`) | index 1 |
| `USER_TEXT_VA` | `0x40000000` (L1 index 1) | `0x80000000` (L1 index 2) |
| Device MMIO L1 blocks | 64-65 (BCM2712 SoC), 124-127 (RP1 via PCIe) | 0 (GICv2, PL011, virtio-mmio) |
| Defined in | `kernel/platform/rpi5/mmu_layout.tkb` | `kernel/platform/qemu/mmu_layout.tkb` |

State: **HAND**, except the load addresses, which follow from the linker
scripts and are pinned by the `_start` row below.

The two maps are roughly inverted, and it is a real physical-memory-map
fact rather than a choice: RPi5's RAM genuinely starts at physical 0, so
its identity block is index 0 and index 1 is free for the user window. On
QEMU `virt`, RAM starts at `0x40000000` -- index 1 -- and the kernel
enables the MMU without a post-enable jump, so the running PC's VA must
already equal its PA at that instant. Index 1 must be the identity block
there, and the user window moves to index 2.

The kernel-identity GiB is not one block (#1032). Its L1 entry points to one
shared L2 page of 2 MiB blocks, Normal memory, EL1 read-write, UXN+PXN;
the block holding the text points to one shared L3 page instead, which maps
`[kernel_text_start, kernel_text_end)` read-only and EL1-executable and the
rest of the block read-write, UXN+PXN. Both pages are
`kernel_identity_l2_table` and `kernel_identity_l3_table`, linker-reserved at
the end of `.bss`; every root's L1 shares them. `.rodata` starts page-aligned
so the last text page holds no data, and the linker scripts assert that the
text starts 2 MiB-aligned and fits in one 2 MiB block. With SCTLR_EL1.WXN
set, no page is writable and executable.

State: **HAND** for the descriptor values; the alignment is CHECKED by the
linker's `ASSERT`s and the constants by `buildcheck_kernel_asm_invariants.py`.

Both primary and secondary entry paths call an `!{mmu_off}` root before
enabling translation. The compiler rejects any reachable operation marked
`requires_mmu`, including intrusive-pool growth, and reports the call path.
The initial page-table pages still come from the reviewed static page
allocator; allocation alone is not the forbidden property because bootstrap
must construct those tables before it can enable the MMU.

## Physical layout of the kernel image

Ascending, in the order the linker script emits them.

Three boundaries here move with every build: `.bss` begins wherever the code
and data ahead of it end, `__bss_end` follows it, and the stack block starts
at the next 32 KiB boundary above that. Their absolute addresses are
deliberately not recorded, and that is a trade worth stating rather than
discovering.

This section used to carry all twenty addresses exactly, and it cost more
than it returned: 73 of the last 76 commits that touched this file moved a
row, so two people working at once conflicted here, over numbers neither of
them had chosen. Seventeen of those rows were not really moving -- they are a
fixed shape riding on a moving base, and written as offsets from that base
they say the same thing and stop churning. What is genuinely given up is the
third state: nobody now watches a 4 KiB growth in `.bss` go past. The image
ceiling below is what still makes somebody look, at the size where looking
earns the interruption.

An exact address for any of the three is one command away and is never stale:

```
llvm-nm-20 kernel/build/rpi5/kernel.elf | grep __bss_end
```

### Load address

<!-- checked: elf-symbols -->

| Symbol | RPi5 | QEMU `virt` | Defined by | State |
|---|---|---|---|---|
| `_start` | `0x00200000` | `0x40000000` | linker script `.` assignment | CHECKED (ELF) |

### The stack block, as one shape

Each row is an offset from `boot_stack_run_bottom`, and both platforms have
the same one: the two linker scripts emit this block identically, so a single
column is the whole truth rather than a summary of two. A platform that
diverges fails this table instead of quietly widening it back to two columns.

Writing them as offsets is also what made the shape's own invariants
checkable rather than asserted. GitHub issue #477's per-core stride -- that
`secondary_percpu_stack_base - percpu_stack_base` must equal
`percpu_stack_group_end - percpu_stack_base` -- is now two subtractions a
reader can do in this table, and the build check does them against the linked
kernels.

GitHub issue #1032 point 5: the lowest 4 KiB page of every run in this block
(every `*_run_bottom`, and every 0x8000 step through the per-core groups) is
a guard page, left unmapped in the kernel identity. The poison band above it
is 12 KiB. The identity's L2 entries for the one or two 2 MiB blocks holding
this block point at L3 pages: the text's when it is the same block, else
`kernel_identity_stack_l3_tables` (two pages in `.bss`). The linker scripts
assert that the block is whole runs and under 2 MiB.

<!-- checked: elf-offsets -->

| Symbol | Offset from `boot_stack_run_bottom` | Defined by | State |
|---|---|---|---|
| `boot_stack_run_bottom` | `+0x00000` | linker script `.stack` | CHECKED (ELF offset) |
| `boot_stack_bottom` | `+0x04000` | linker script `.stack` | CHECKED (ELF offset) |
| `boot_stack_top` | `+0x07ff0` | linker script `.stack` | CHECKED (ELF offset) |
| `secondary_stack_base` | `+0x08000` | linker script `.stack` | CHECKED (ELF offset) |
| `secondary_stack_run_bottom` | `+0x08000` | linker script `.stack` | CHECKED (ELF offset) |
| `secondary_stack_bottom` | `+0x0c000` | linker script `.stack` | CHECKED (ELF offset) |
| `secondary_stack_top` | `+0x0fff0` | linker script `.stack` | CHECKED (ELF offset) |
| `secondary_stack_group_end` | `+0x10000` | linker script `.stack` | CHECKED (ELF offset) |
| `percpu_stack_base` | `+0x20000` | linker script `.stack` | CHECKED (ELF offset) |
| `overflow_stack_run_bottom` | `+0x20000` | linker script `.stack` | CHECKED (ELF offset) |
| `overflow_stack_bottom` | `+0x24000` | linker script `.stack` | CHECKED (ELF offset) |
| `overflow_stack_top` | `+0x27ff0` | linker script `.stack` | CHECKED (ELF offset) |
| `irq_stack_run_bottom` | `+0x28000` | linker script `.stack` | CHECKED (ELF offset) |
| `irq_stack_bottom` | `+0x2c000` | linker script `.stack` | CHECKED (ELF offset) |
| `irq_stack_top` | `+0x2fff0` | linker script `.stack` | CHECKED (ELF offset) |
| `percpu_stack_group_end` | `+0x30000` | linker script `.stack` | CHECKED (ELF offset) |
| `secondary_percpu_stack_base` | `+0x30000` | linker script `.stack` | CHECKED (ELF offset) |
| `percpu_stack_end` | `+0x60000` | linker script `.stack` | CHECKED (ELF offset) |
| `usable_ram_start` | `+0x60000` | linker script, `ALIGN(4096)` | CHECKED (ELF offset) |

### The RP1 DMA arena (RPi5)

`.bss` starts with `rp1_dma_arena_start`..`rp1_dma_arena_end`: 256 KiB aligned
to its size, holding every object GEM and xHCI are given. The PCIe inbound
window opens over exactly this span (#1032), so the alignment gap before it
and the padding after it are the cost of confinement, not spare room.

### The image ceiling

`_start` to `usable_ram_start` is the whole kernel image. Ordinary growth
moves it a few kilobytes at a time and no longer changes this document, so
this row is the one a person is asked to look at -- and it is deliberately
the one row `--update` refuses to move for you.

<!-- checked: elf-ceiling -->

| Span | Ceiling | State |
|---|---|---|
| `usable_ram_start` - `_start` | `0x018C0000` | CHECKED (ELF ceiling) |

Raised from `0x400000` on 2026-09-12, when reserving boot and per-core
stacks for cores 2 and 3 took RPi5 to `0x408000` (4.03 MiB). QEMU was
`0x178000` (1.47 MiB); it embeds no root filesystem, so RPi5 is the
platform this bound is about. The growth was `0x30000`, all of it stacks.

The new value covers the next step already in view. With
`KERNEL_MAX_CORES` at 4 -- measured in a scratch build before that change
landed -- RPi5 is `0x440000` (4.25 MiB) and QEMU `0x1b8000`, and `.bss`
grows by about 244 KiB of per-core arrays. `0x4c0000` leaves 512 KiB above
that, close to the 448 KiB the previous value left when it was set.

Raised from `0x4c0000` to `0x4d0000` on 2026-09-30 by the maintainer's
decision, when the block-I/O failure injection, the ext2 recovery state and
the boot fixture that exercises them (#595) took RPi5 to the old ceiling. The
growth is `.bss` and code, not file bytes, so it costs no SWD time.

Raised again from `0x4d0000` to `0x520000` on 2026-09-30, after the maintainer
enlarged the fixture root filesystem from 2560 to 2816 blocks (256 KiB). The
image is embedded in `.data`, so this growth is file bytes: about 1.4 s more
SWD transfer on each RPi5 lane run. The image had only 43 free blocks left,
which is what stalled a boot once a 15-block ELF was added to it.

Raised from `0x520000` to `0x540000` on 2026-10-17 by the maintainer's
decision (safety first; space efficiency may be revisited later), when moving the exec staging and the syscall scratch into slot
pools (#638) added about 3.3 KiB of RPi5 code and the image end crossed its
next 32 KiB step to `0x520000`. The growth is code (wrappers that acquire and
release a slot around each scratch-using handler), plus 64 bytes of slot
words; the staging buffers themselves only moved. About 0.02 s more SWD time.

Raised from `0x540000` to `0x880000` on 2026-10-25 by the maintainer's
decision on GitHub issue #742 (option b: one board build, the rootfs sized
from content), when the fixture root filesystem grew from 2816 to 6144
blocks (6 MiB) to hold stress-ng and hackbench beside BusyBox and the
existing fixtures, with about 517 blocks free. The image is embedded in
`.data`, so this growth is 3.25 MiB of file bytes: roughly 18 s more SWD
transfer on each RPi5 lane run. The ceiling leaves 160 KiB above the
0x858000 the build reached.

Raised from `0x880000` to `0x18c0000` on 2026-12-25 for the 16 MiB block
store (`kernel/drivers/block/block_store.tkb`) and its 256 KiB of names and
use times. All of it is `.bss`, so it costs no SWD time, and the page cache of
GitHub issue #2369 takes its place.

What the span costs is not one number. The RPi5 lane loads the ELF with
OpenOCD's `load_image ... elf`, which writes each LOAD segment's file
contents, so SWD time follows the file bytes -- mostly the embedded root
filesystem, which since GitHub issue #1218 is the compressed container
(`kernel/build/user/ext2.tkz`, about 3.4 MB in `.rodata` for the 8 MiB
image; the 2 MiB that #1998 added are zero blocks of `/pad` and cost 8.4 KiB) rather than the raw image in `.data`. It does not follow the span. `.bss`
and `.stack` are NOBITS, and growth in either costs no transfer time; all
of this raise is growth of that kind. A growth that adds file bytes is the
kind that costs SWD time.

### What still holds the boundaries that have no row

`scripts/buildcheck_kernel_memory_map.py` reads these out of both linked kernels
on every `make kernelbuild`:

- `_start` < `__bss_start` <= `__bss_end` <= `boot_stack_run_bottom` <
  `usable_ram_start`, so the image is in the order this section claims it is.
- `__bss_start` and `usable_ram_start` are page-aligned.
- `boot_stack_run_bottom` is 32768-aligned. That is what makes bit 14 of an
  address say which half of a stack region it is in, which the generated
  exception entries depend on -- see "Kernel stacks" below.

The boot stack is also core 0's idle stack (GitHub issues #592, #821, #831):
`main()` never returns, and once it hands off to PID 1 nothing else stands on
it. It sits directly below the secondary boot stacks with their stride, so it
is entry 0 of one idle stack array, and every core idles on the stack it
booted on: every core's idle stack top is `boot_stack_top` plus its core
index times that stride (`.Lidle_stack` in `user_entry.S`). Core 0 had a
separate 32 KiB idle stack here until #831, while the boot stack still held
`main()`'s suspended frames and the static slot-0 record's context.

`stack_top` is an alias of `boot_stack_top`, kept because `entry.S` names
it. `percpu_stack_end` and `usable_ram_start` are the same address:
`.stack` ends where the page pool begins, and it is already page-aligned.

The rows from `percpu_stack_base` to `percpu_stack_group_end` are core 0's
PER-CORE stack group, and `secondary_percpu_stack_base` is where cores 1 to 3
begin: three more copies of the same shape, one stride apart, so
`percpu_stack_end` sits four strides above `percpu_stack_base`. The named
symbols are core 0's; each core's entry path puts its own byte offset into
TPIDR_EL1, and the generated exception entries add it.

The secondary boot stacks have the same arrangement.
`secondary_stack_base` to `secondary_stack_group_end` is core 1's, and
cores 2 and 3 follow at that stride, with no symbols of their own. Their
entry code derives the stride from those two symbols. So the block reserves
storage for four cores whatever `KERNEL_MAX_CORES` says. The allocator
capacity fell by 48 pages when cores 2 and 3 were added: two 32 KiB boot
stacks and two 64 KiB per-core groups.

### An address between `_start` and `usable_ram_start` is kernel image

...and an address at or above `usable_ram_start` is a page the allocator
handed out, or free. Nothing else lives in between.

## Kernel stacks

**Every kernel stack in this kernel has the same shape**: 16384 bytes of
usable stack occupying the UPPER half of a 32768-byte-aligned 32768-byte
virtual region. The lowest 4 KiB in the lower half are unmapped and
the next 12 KiB are reserved and poisoned.

That uniformity is load-bearing, not tidiness. It makes bit 14 of an
address say which half it is in -- 1 inside a stack, 0 below it -- for
every kernel stack, with no per-stack base to load and no memory access.
The generated exception entry tests exactly that bit
(`kernel/arch/arm64/kernel/exception_frame.tkb`'s `stack_guard_shift`), so
a stack of some other size or alignment would be reported as an overflow
on every exception taken while standing on it.
The IRQ entries, Current-EL-SPx synchronous entry, and Lower-EL-AArch64
synchronous entry run this check before saving their exception frame. A
failure switches to this core's overflow-report stack before reporting and
parking.

| Stack | Where | Held to the shape by |
|---|---|---|
| Boot | `.stack`, symbols above | `kernel_linker_stacks_well_shaped()` at runtime |
| Secondary core | `.stack`, symbols above | same |
| Overflow report | `.stack`, symbols above | same |
| IRQ handler | `.stack`, symbols above | same |
| Per process | a guarded alias backed by seven independently allocated pages on demand | `scheduled_process_table_probe` |

riscv32 has the same shape, with the same `.stack` block in the two linker
scripts of `kernel/tests/riscv32_core/` (#2501). `kernel/arch/riscv/mm/mmu.tkb`
leaves the guard pages out of the leaf tables of the text's 4 MiB megapage and
of the next one, which the block may reach into; the scripts assert that it
ends there. The guards take no RAM of their own, since each run's lower half is
reserved anyway, and the second leaf table is 4 KiB of BSS. The trap
entry's stack guard (`kernel/arch/riscv/kernel/kernel_trap.tkb`) tests bit 14
of `sp` and moves to the hart's overflow stack. The stacks of the riscv32
harness images are smaller, have no runs and are not guarded.

Process stacks use L1 indices 8 through 15, shared by every root (arm64; for
riscv32 see `kernel/arch/riscv/mm/stack_slot.tkb`). The
8 GiB virtual reservation represents one aligned slot for each potential
first backing page in the existing identity-mapped physical GiB. Eight shared
L2 pages occupy 32 KiB in BSS. Each 2 MiB band gets a single L3 page on
its first mapped slot and returns that page when its last slot is evicted.
The first physical page anchors the slot. Seven independently owned pages
back the stack and poison band in logical order. The guard VA has no
backing page, and each backed alias is privileged, writable, UXN and PXN.
The backing remains owned while an identity alias exists. Extents outside
the present kernel identity window require a direct-map extension before
they can supply process stacks.

Pool chunks (`linux_user/intrusive_pool/intrusive_pool_lib.tkb`) are also aligned page runs,
of 1 to 8 pages depending on the pooled type's size. They are not stacks,
but they share the property that makes an address answerable: a run is
aligned to its own size, so masking an address gives its chunk base.

State: **HAND**. The numbers behind it are CHECKED (const) below.

The ASID configuration has literal initial payloads 8/255 in its private
initializer library. Source-policy and linked normal/debug image checks bind
those actual defaults and debugger-visible word layouts; they are not a
separate configurable `const` limit.

<!-- checked: consts -->

| Constant | Value | Defined in | State |
|---|---|---|---|
| `PAGE_SIZE` | 4096 | `kernel/mm/page.tkb` | CHECKED (const) |
| `BOOTSTRAP_PAGE_COUNT` | 2048 | `kernel/mm/page.tkb` | CHECKED (const); pre-DTB page tables only, not runtime capacity |
| `KERNEL_STACK_PAGES` | 4 | `kernel/kernel/process.tkb` | CHECKED (const) |
| `KERNEL_STACK_SHIFT` | 14 | `kernel/kernel/process.tkb` | CHECKED (const) |
| `USER_SPACE_PAGE_COUNT` | 262144 | `kernel/arch/arm64/mm/mmu.tkb` | CHECKED (const) |
| `USER_RANGE_WINDOW` | `0x40000000` | `kernel/mm/user_memory.tkb` | CHECKED (const) |
| `PROCESS_HEAP_PAGES_DEFAULT` | 128 | `kernel/mm/process_image.tkb` | CHECKED (const) |
| `MMAP_REGION_FIRST_PAGE` | 196608 | `kernel/mm/process_image.tkb` | CHECKED (const) |
| `MMAP_REGION_PAGES` | 57344 | `kernel/mm/process_image.tkb` | CHECKED (const) |
| `PROCESS_STACK_LOW` | 253953 | `kernel/mm/process_image.tkb` | CHECKED (const) |

Derived, so **HAND** -- each is arithmetic on the rows above, stated here
because these are the numbers people actually quote:

| | | |
|---|---|---|
| `KERNEL_PROCESS_STACK_SIZE` | 16384 | `KERNEL_STACK_PAGES * PAGE_SIZE` |
| `KERNEL_STACK_RUN_BYTES` | 32768 | twice the above |
| Runtime page pool | DTB-derived | normalized page-aligned extents at or above `usable_ram_start` |
| Runtime metadata | DTB-derived | `sizeof(PageMeta)` per managed page plus one `PageExtent` per normalized extent, reserved from discovered RAM |

## A page is 4096 bytes of payload

All of it. The allocator keeps its per-page state -- occupancy, owner tag,
mapping refcount, free-list link, and physical address -- in runtime-sized
side storage (`PageMeta`), not inside the page.

It was not always so, and the history is the useful part. Issue #353 moved
the allocator's owner metadata INTO the last `PAGE_META_BYTES` (128) of
every page, so a page was 3968 bytes of payload; two bugs came from code
that assumed 4096, one of them a kernel stack whose first push landed
inside its own page's metadata and forged a pool chunk header. Issue #377
then made a contiguous run all payload, because a multi-page kernel stack
cannot have holes every 4096 bytes -- and issue #350 moved the one
consumer's chunk header back inside its own chunk for the same reason.

That left a reservation with no consumer, and worse: `intrusive_pool` sizes
a chunk as `pages * PAGE_SIZE` with its header at the chunk's far end, so
for a one-page chunk the pool's header and the allocator's "reserved"
region were the same 128 bytes. Issue #390 deleted the reservation, and
with it `PAGE_META_BYTES`, `PAGE_USABLE_BYTES`, `page_meta_at`,
`page_meta_clear` and `PageMeta.in_run`. Every page got its last 128 bytes
back across the runtime-discovered page inventory.

**What still holds**: a pool asks `page_owner_tag_at` -- the side array --
whether a page is tagged `PoolChunk` before it dereferences anything, and a
freed page reads `Unowned`. That is what makes a forged chunk header
unreachable, and it never depended on the in-page region.

## Virtual layout of a user process

One address space per process, with its own ASID and its own L2/L3 tables.
The backing pages come from the same physical pool as everything else --
the VAs below are purely virtual and have no physical meaning.

State: **HAND** throughout; the constants are CHECKED (const) above.

| Region | VA | Notes |
|---|---|---|
| Window base | `USER_TEXT_VA` | `0x40000000` on RPi5 and on riscv32, `0x80000000` on QEMU |
| Window size | `USER_RANGE_WINDOW` = 1 GiB | what `user_range_check` accepts |
| Window pages | `USER_SPACE_PAGE_COUNT` = 262144 | 1 GiB at `PAGE_SIZE` |
| Text / rodata / rw | from page 0 upward | laid out by the ELF loader, `kernel/mm/process_image.tkb` |
| Heap | above the image | `PROCESS_HEAP_PAGES_DEFAULT` = 128 pages, mapped at exec; `brk` moves inside it and nothing else takes from it |
| mmap region | pages `MMAP_REGION_FIRST_PAGE` (196608, 768 MiB in) to 253951 | `MMAP_REGION_PAGES` = 57344 pages, 224 MiB: `mmap` takes free pages from its top down and `munmap` gives them back; a per-root record holds the maps, a sorted array of page ranges with what each allows (`VmaTable`, `kernel/mm/vma.tkb`); a private anonymous page is mapped zeroed on its first touch, a shared one and a file's copy (#2371) at `mmap` |
| Stack guard | page 253952, unmapped, below `stack_low_page` | between the region and the stack |
| Stack, lowest page | `stack_low_page` = `PROCESS_STACK_LOW` | 253953 for every image, one guard page above the region |
| Stack, top page | `USER_SPACE_PAGE_COUNT - 1`, on riscv32 `- 2` | `process_stack_top_page()` |
| Signal return page | riscv32 only: `USER_SPACE_PAGE_COUNT - 1`, 0x7FFFF000 | one page of the kernel's text, read-execute, the same in every process (`kernel/arch/riscv/kernel/user_sigreturn.S`): rv32's `struct sigaction` has no restorer (#1563) |

A page index in this table becomes an address as
`USER_TEXT_VA + index * PAGE_SIZE`.

The layout is the same for a static image and a dynamic pair:
`process_layout_assumption` asserts that two images of
`DISTRO_ELF_SPAN_MAX` and the heap end below the mmap region, and that the
region, the guard page and the initial stack pages fit below the window's
last page. The region and the stack are virtual reservations, not eager
allocations: their pages are mapped on an EL0 translation fault (and, for a
held mmap page, when a syscall's user range reaches it). Neither is part of
execve's page reservation (#1079), which counts only what exec maps.

A static program can be linked at fixed addresses (`ET_EXEC`): Takibi's own
riscv32 programs are, for example with `ld.lld --image-base=0x40010000`. Its
addresses are then those of this table:

| riscv32 and RPi5 | QEMU arm64 | What |
|---|---|---|
| `0x40000000` to `0x50000000` | `0x80000000` to `0x90000000` | the image, `DISTRO_ELF_SPAN_MAX`; one that begins below or ends above is refused. The heap follows the image |
| `0x70000000` to `0x74000000` | `0xB0000000` to `0xB4000000` | the mmap region, on riscv32 with a mapping of `/dev/fb0` |
| `0x74001000` to `0x80000000` | `0xB4001000` to `0xC0000000` | the stack |

What a linker takes by default lies below the window and is refused: `0x10000`
on riscv32, where the kernel's device mappings are; `0x200000` (lld) and
`0x400000` (GNU ld) on arm64, where the first GiB is the kernel's RAM on the
RPi5 and the devices on QEMU. The window's base is not the same on the two arm64
machines, so an arm64 program that is to run on both must be position
independent (`ET_DYN`), as Takibi's own are.

## Device MMIO

Identity-mapped as 1 GiB L1 blocks, device-nGnRnE, UXN+PXN.

State: **HAND** -- read from each platform's `mmu_layout.tkb`.

| Platform | L1 indices | Covers |
|---|---|---|
| RPi5 | 64-65 | BCM2712 SoC peripherals, including the VideoCore mailbox |
| RPi5 | 124-127 | RP1's PCIe-translated MMIO/BAR window: UART, xHCI, GEM |
| QEMU `virt` | 0 | GICv2 (`0x08000000`), PL011 (`0x09000000`), virtio-mmio (`0x0a000000`) |

An L1 index is `PA >> 30`, so index *n* covers `[n GiB, (n+1) GiB)`.

## Answering the question this document exists for

Given an address from a boot log or an oops line:

1. Below `_start`? Not this kernel's. On RPi5 that includes everything
   under `0x200000`, which is where a bad "kernel stack base" landed once.
2. Between `_start` and `__bss_end`? Kernel image -- text, rodata, data,
   or bss.
3. Between `__bss_end` and `usable_ram_start`? One of the four
   linker-provided stacks. Which one, and which half, from the symbol
   table above: an address in a run's LOWER half is an overflow that has
   already happened.
4. At or above `usable_ram_start`, below the pool end? A physical page
   from `kernel/mm/page.tkb`. **Ask it who holds the page**:
   `page_owner_description(pa)` answers in a phrase -- a page table, a
   user mapping, a pool chunk, a kernel stack run -- and
   `page_owner_tag_at(pa)` answers as a value. Whether it is live and
   whether it is part of a run are in
   `boot_page_pool.meta[(pa - usable_ram_start) / 4096]` beside the tag.
5. In `[USER_TEXT_VA, USER_TEXT_VA + 1 GiB)`? A user virtual address --
   which process's depends on the live ASID/TTBR0. Translate it with
   `address_space_user_physical(root, va)` and then go back to step 4:
   "this process's text page is also a kernel stack run" is a sentence
   those two steps produce and that nothing else does.
6. `PA >> 30` in a device row? MMIO.

## Related documents

- `kernel/RESOURCE_LIMITS.md` -- how much of each resource exists, and
  what happens when it runs out. This document says where; that one says
  how many. `page_owner_description` says who.
- `kernel/RUNTIME_STATE.md` -- the mutable global state and who owns it.
- `kernel/README.md` -- the kernel's own overview and current limits.
