# Scoped memory-safety contract inventory

This is a property and premise inventory, not a soundness theorem or a
Rust-equivalence claim. Source baseline: 7749c2a0 (2026-11-17), containing the
7a3c452c initialization integration. SPEC.md is normative for the language,
and [MEMORY_MODEL.md](MEMORY_MODEL.md) defines what a correct memory access
is: places, permissions, borrows, facts, data races and the obligations of
`unsafe`. This file does not restate those definitions. It records which
properties had what evidence, and which premises they rest on, at the
revisions it names. Historical pilot
results in MEMORY_LINK_PILOT.md and MEMORY_CROSS_STRUCTURE_PILOT.md describe
experiments at their stated revisions, not today's acceptance verdicts.

## Claim boundary

There are two distinct questions: what every accepted program in a safe
language subset guarantees, and what the maintained kernel guarantees under
its enforced build policy and audited interfaces. A green kernel build does
not answer the first. The present inventory establishes neither blanket
claim; unresolved rows below are obligations, not exemptions.

The initial analysis envelope is typed Takibi with checked indexing,
initialization contracts, supported direct-call provenance, affine/linear
owners and checked guards. It excludes executing a raw dereference or an
unsafe assertion as a *safe operation*. Calling an abstraction implemented
with unsafe still depends on that abstraction's stated preconditions and
implementation. An absence of an unsafe effect in a caller alone does not
prove that its inputs, allocator or external environment are valid.

Configurations examined here are the maintained AArch64 QEMU and RPi5 main
source sets and AMD64 compiler controls, using the default trap rejection.
The kernel additionally enforces raw-authority confinement, execution-model
and source/build policies from the root Makefile. This document introduces
no new accepted programs, exclusion flag, trust allowance or runtime fallback.
The final supported subset and any narrowing of the target claim require a
maintainer decision after the inventory has been exercised.

The rows below use the terms of MEMORY_MODEL.md. In reading them, note what
one kind of evidence does not show about another. An index or numeric address
does not establish allocation identity, permission, lifetime or freshness.
Alignment and valid representation are independent of initialized-byte
coverage. An initialized pointer value says nothing about its pointee.
Distinct parameter names, selector spellings or lifetime indices do not
establish separation. An arithmetic proof cannot establish the ordering or
completion of another core or a device. Fairness and functional correctness
are separate properties, except where safe reclamation explicitly needs
progress or quiescence.

Final claim (maintainer decision 2026-12-09, #1513): the claim of #1513 is
this document's scope, conditional on the trust premises it names. These
premises are compiler, LLVM and assembly correctness; layout and extraction
rules; token mint uniqueness; allocator contracts; destination mapping, COW
and the user access window; hardware table-walk completion; and protocol
ordering beyond modeled bounds. The [scoped Rust 1.91.0
comparison](RUST_MEMORY_SAFETY_COMPARISON.md) is a narrower demonstrated
claim covering only its recorded properties. It is not whole-language
equivalence. Two items are outside #1513 and stay with #203: the deferred
Pipe same-prefix proof and the remaining user-visible byte inventory below.

## Finite initial obligation matrix

Each bad shape is an obligation to reject or to place behind an explicit,
reviewed trust boundary. A mechanism column is not a claim of complete
coverage. Existing source tests are in test/test_takibi.ml unless named.

| Property and bad shape | Current enforcement / positive control | Remaining premise or missing evidence | Owner |
| --- | --- | --- | --- |
| Bounds: read element N from an N-element object | Refined intervals, checked indexing and default trap rejection; narrowed in-range indexing generates code | Layout, lowering and external slice length/address truth; solver checks extracted arithmetic only | #637, #954, #986 |
| Initialization: read an unwritten scalar/array element | Init_flow leaves and intervals; `local array: an unwritten element rejects` versus complete counted fill | Raw writes/assume_init and external outputs are audited; export coverage below is incomplete | #203, #954 |
| Padding: publish init after only field stores, then view bytes | Whole init checks padding; init_fields permits typed fields only; `whole init rejects unwritten padding` versus zero-filled producer | Extraction/transfer rules and layout remain compiler trust; mutable aggregate calls discard old padding | #203, #986 |
| Selected storage: fill slot A, consume slot B; release and reacquire | Selector/authority-sensitive facts; `slot facts: different live owners stay distinct`, same-owner and explicit refill controls | Token mint uniqueness/exclusivity; no inference that two selectors are distinct allocations | #203, #637 |
| Representation/alignment: reinterpret arbitrary bytes as a reference or constrained value | Cast/type restrictions, zero_fill representation gate, checked typed API boundaries | Arbitrary raw/integer conversions, backend placement and FFI representation need audit; no universal provenance claim | #637, #986 |
| Aliasing/frame: modify a certified link through another parameter or global | Body-derived footprints and inferred separation; direct callers discharge separation; init-link concrete-heap oracle | Unknown aliases invalidate supported facts; general stored aliases, indirect calls and integer round trips need consumer controls | #637, #954, #132 |
| Lifetime: free/move authority while a derived view remains usable | Owner/guard-derived views, held spans and body-checked borrows summaries; real exec-metadata result/copy/match/release/reuse controls | Legacy @ contracts retain their separately reviewed boundary; general heap provenance, reclamation and physical owner/storage correspondence remain premises | #637, #132, #1159 |
| Reuse/freshness: old view reaches a removed/reinserted slot | Linear consumption and generation-indexed API rules | Allocator freshness, failed/partial construction, teardown and shared backing require real-consumer coverage | #637, #638, #132 |
| Concurrency: use wrong guard or expose guarded payload through bytes | guarded_by identity, no_copy and typed bulk gates; matching-guard access | Physical mutual exclusion, guard mints, interrupt/preemption transitions, publication/reclamation and raw paths remain distinct obligations | #638, #1159, #986 |
| Devices: CPU reads before DMA completion or reuses an in-flight buffer | Typed device/protocol owners and cache/DMA APIs; bounded models and selected instruction ties | Physical coherence, actual completion, hardware ordering and storage lifetime; QEMU is not hardware evidence | #637, #986 |
| Independent checking: an extracted arithmetic or coverage claim admits a counterexample | Arithmetic/finite coverage re-check plus planted-fault controls; concrete heap oracle for Init_link | Z3 does not reconstruct execution or validate arbitrary extractor/transfer rules; LLVM/assembly correctness is trusted | #986, #954, #955 |

Bounded protocol checks are evidence only at their stated bounds and code
ties (kernel/models/README.md). The matrix does not promote a modeled
protocol to global race freedom. The [scoped Rust 1.91.0
comparison](RUST_MEMORY_SAFETY_COMPARISON.md) records property-level
evidence and unresolved boundaries. Whole-language equivalence remains
unresolved.

## Original initialization acceptance re-audit

On the source baseline above, `make build` succeeded and the unchanged
`init-contracts` group passed all 111 cases. The exact first Takibi code
blocks from the #1511 and #1512 issue bodies were compiled as independent
AMD64 files, with `--external-entry main` (and `--external-entry leak` for
the padding example). No generated control was executed.

| Control | Compiler exit / object | Specific verdict |
| --- | --- | --- |
| Original #1511 padded record producer | 1 / absent | ensures needs p initialized, including padding |
| Same producer with zero_fill(p) before field writes | 0 / present | Byte-view consumer generates code |
| Original #1512 two live distinct slots | 1 / absent | peek requires storage[v1.index].buf initialized |
| Same source with peek(a) | 0 / present | Same-slot helper chain generates code |
| Same source with fill(b) before peek(b) | 0 / present | Disjoint-slot use generates code after initialization |
| Real syscall probe: release initialized slot, acquire fresh, format fresh | 1 / absent, both targets | syscall_exec_format requires syscall_scratch[v2.index].file_buffer initialized |
| Same real mutation, zero-fill fresh.file_buffer before formatting | 0 / present, both targets | Complete source sets generate objects and solver obligations |

The real mutation changes only kernel_syscall_filesystem_unconfigured_probe:
keep the original fill, release slot, acquire fresh, call
syscall_exec_format(fresh, 0), then release fresh. It was compiled in an
isolated source snapshot using the exact main-object command lines expanded
by `make -n -W kernel/kernel/syscall.tkb kernel/build/qemu/main.o
kernel/build/rpi5/main.o`; only output/facts paths and compiler location
changed. Both negative commands independently returned nonzero and the
initialization diagnostic. Both positive emitted obligation sets passed
scripts/buildcheck_range_obligations.py: cold initialization solver time
3.39 s QEMU and 3.99 s RPi5, within the unchanged 5.0 s ceiling. These are
compilation and arithmetic/coverage results, not kernel execution evidence.

Maintained controls additionally cover conditional output success/failure,
record-array prefixes, typed copies/stores, mutable-call padding loss,
whole-byte restoration and readonly preservation. The existing planted
padding fault in scripts/buildcheck_range_obligations.py requires a SAT
counterexample under the internal fault flag. Slot controls test extraction
by comparing distinct selectors, consumption, selector mutation and branches;
the solver alone cannot detect a collapsed selector supplied as a premise.

For size and overlay decisions, the [extraction controls](RANGE_OBLIGATIONS.md#the-other-type-size-decisions-github-issue-1233)
check the emitted formula and omission report independently of Z3. The
`sizeof(SrcLoc)` control records an unsupported recount, and the
`sizeof(u32)` control emits its formula. The report covers decisions
that reach the extractor. A census of accepted decisions that bypass
the extractor remains an open compiler evidence obligation.

The historical procfs_put_usize omitted-digit-store mutation was also
re-run on both complete target source sets. Both now reject at digits[at]
with the uninitialized-read diagnostic. The historical accepted result in
MEMORY_CROSS_STRUCTURE_PILOT.md therefore does not describe current behavior.
The current local-array regression group covers omitted and sparse stores
and a complete counted fill; SPEC.md now includes uninitialized local
arrays in its tracked-place inventory.

No new production annotation, runtime store, unsafe site or storage was
needed for this re-audit. Slot mint uniqueness and raw-memory assumptions
remain named trust, rather than being discharged by these controls.

## Solver checkpoint on the direct TCP send revision

A clean allcheck passed on 8f6832d8e (2026-11-20), including the maintained
QEMU and RPi5 kernels. Their main-object obligation sets contain 2,230 and
2,533 SMT inputs, respectively. The pinned Z3 gate passed on both. Cold
initialization checking took 3.43 s on QEMU and 4.04 s on RPi5 against the
5.0 s budget per target. The maintained fault controls obtained counterexamples
for deliberately incorrect range, indexing, initialization coverage, path
facts and padding obligations. The selector and reuse tests above and the
Init_link concrete-heap oracle check separate premises that a solver cannot
recover from the emitted arithmetic alone.

This checkpoint covers extracted arithmetic and finite byte-coverage
obligations under the documented compiler and external premises. The direct
send path uses the TX frame. At this checkpoint the TCP receive extent
was still open. The later RX contracts are described below.

## User-visible byte paths: initial coverage inventory

The linked QEMU and RPi5 compiler call graphs agree on the callers of
the two bulk copy-out entries. `copy_to_user` is reached from
`copy_to_user_span`, `syscall_prlimit64_with`, `syscall_syslog_copy`,
`syscall_terminal_ioctl`, `syscall_pty_ioctl`, `syscall_uname_with`,
`syscall_getrandom`, `linux_stat_write`, `syscall_attribute_read_with` and
`syscall_getcwd_with`.
`copy_to_user_span` is reached from `syscall_buffer_copy`,
`syscall_read_procfs`, `syscall_ext2_read_chunk`,
`syscall_link_write`, `syscall_write_sockaddr`,
`syscall_getsockopt`.
Reads of a pipe and of a TCP connection go through `syscall_buffer_copy`,
which copies from the pages of the ring that holds what has arrived.
The inventory covers these direct calls; scalar writes, mapped pages
and external stores have separate boundaries below.
`scripts/buildcheck_copyout_caller_inventory.py` compares the two caller
sentences above with the direct function-level callers in both compiled
call graphs. It checks names and edges only: it does not check branches
within a function, physical call-site counts, provenance, aliasing or
initialization.

`readv` reads each descriptor through the checked user read range.
For regular ext2 files with a retained position, the vector keeps the
same position guard and uses `syscall_read_position` per element.
Scalar and vectored ext2 reads then share `syscall_ext2_read_chunk`,
whose copyout uses the initialized prefix returned by the ext2 reader.
Reads and writes of a pipe and of a TCP connection check the user iovec
before any wait, and look at the record again after it. The original process
identity is kept across the wait, and the resumed process witness is used to
check and write the destination. Other backends use
`syscall_read_segment` as scalar `read` does. Empty segments do no writes,
short transfers stop the vector, and a later fault returns any completed
prefix. The vector loops delegate payload stores to the selected backend,
including the deferred Pipe scope.

The maintained TCP payload fixture checks an eight-byte transfer with
an empty middle segment, then a separate eight-byte transfer before a
faulting one-byte null tail. The fixture checks both returned counts
and checks after each call that the following eight prefilled bytes
retain their value. It attributes initialization of the first eight
bytes to the reads. The subsequent ordinary TCP read also requests and
returns eight bytes and checks the eight prefilled bytes after them.
The fixture-only change adds 160 bytes to the payload ELF against
`375b0a596`. Both raw ext2 images stay at 6 MiB. The packed fixtures
shrink by 73 bytes, and the RPi5 linked read-only size drops by 80
bytes. The QEMU ELF is byte-identical. Writable sections and first
usable RAM addresses stay the same on both targets.

The 2026-12-03 audit of the normal QEMU and RPi5 builds at `e80a396e0`
matched eight direct `copy_to_user_span` call sites. That tally counts
physical call sites in the source at that commit, not caller functions,
and the caller check above does not recompute it. Both builds emit
caller initialization obligations for readlink, getpeername, ext2 chunk
reads, procfs segment reads and pooled TCP copyout. That audit also
found three untracked source views. The two Pipe ring segments still
rely on the locked ring cursor and its written ranges, and so does a TCP
read since #1957, whose bytes come from the same kind of ring.

| Boundary / consumers | Current check | Remaining audit |
| --- | --- | --- |
| copy_to_user | borrow init []const u8; length check, COW resolution, UserAccessWindow | Source construction/provenance and actual source lifetime; destination mapping/assembly are trusted |
| copy_to_user_span | borrow uninit source with requires init(source[offset..<offset + length]); checked tail forwards to copy_to_user | Untracked source ranges and the alias or lease identity each path relies on |
| Pipe reads (two wrap segments) | Projected lock identity, bounded cursor stores, and copy_to_user_span from pipe_of(owner).buffer | Written ring ranges across wrap/reuse and exact consumption of the successful prefix from the same locked cursor across VM and COW |
| TCP reads (the connection's receive ring) | `tcp_ring_append` stores the accepted bytes of a segment from the bounds-checked frame and then advances the ring's length. The read copies at most that length from the ring's pages with `copy_to_user_span`, and consumes what it copied | Written ring ranges across wrap and reuse, as for a pipe; the frame's bytes are the peer's, and the driver's reported DMA extent, completion and cache transition remain trusted premises |
| procfs file reads | `procfs_render_file` initializes `[0, total)`. With `offset < total`, the read copies `min(total - offset, requested)` bytes from the selected scratch slot and then updates the offset | Renderer input provenance, destination faults and file-offset semantics |
| ext2 file reads | `Ext2ReadResult::Read(n)` establishes the initialized prefix `[0, n)` of the supplied output slice. Each syscall iteration copies that prefix before updating the file offset and delivered count. The initial EL0 fixture checks that a five-byte read at file EOF returns zero and preserves all five prefilled destination bytes | Under the same `Ext2Slot`, the reader fills a hole with a block of zeros or requires `block_read` to return `Ok` for an allocated block. The read clips the source span to the block boundary and inode EOF before copying. Actual byte fulfillment on successful block reads, destination faults and partial-result semantics remain separate premises |
| syslog snapshot reads | `kernel_log_snapshot_copy` initializes the prefix it returns. The syscall holds one snapshot guard and passes the same scratch slice to `copy_to_user` after checking `staged == chunk` | The builder resets the snapshot length to zero, stores each byte before increasing the length, and restores the saved length if it discards a record. The same guard protects construction and copying. This source invariant relies on the guard implementation. Destination faults and partial-result semantics are separate. |
| prlimit64 | Two checked 8-byte stores initialize the full 16-byte output in the borrowed scratch slot before `copy_to_user`. The RLIMIT_NOFILE fixture checks a read with adjacent sentinels, a combined update and old-pair read, and a reversed input pair that leaves the output and live limit unchanged | Physical slot exclusion, destination faults and other rejected updates |
| procfs executable link | The path snapshot initializes the input workspace. The executable-path producer accepts an uninitialized destination and proves that it initializes the prefix counted by its result, independently of what bytes the workspace contained. The syscall clips that count to capacity and exports it with `copy_to_user_span` | The zeroed record starts with length zero. Successful exec and fork fill the stored prefix before setting the private length. The nested exec fixture checks short-copy canaries, failed exec and fork. Prefix/length agreement follows from these record writers; destination mapping remains a separate premise |
| uname | Each of the six field producers clears its own 65-byte scratch slice, writes its value and establishes initialization of the full field. The syscall exports the same 390-byte view containing those six fields with `copy_to_user`. The successful peer TTY fixture checks all six field tails and adjacent sentinels | Physical slot exclusion, other field values and faulting destinations |
| extended attributes | The syscall clears the file buffer of its scratch slot. `ext2_attribute_get` and `ext2_attribute_names` store into it and return the length, and the syscall exports that prefix with `copy_to_user` after it has compared the length with the buffer and with the size the caller gave | The values are the disk's bytes. That the stored prefix is as long as the returned length follows from the two readers in `kernel/fs/ext2`; destination faults |
| getrandom | Each step fills a whole 64-byte ChaCha20 block on the kernel stack and copies a prefix of it, inside one user page, with `copy_to_user`. The getrandom probe checks lengths up to 2496 bytes, sentinels and a bad address | The key and the uniqueness of each request's nonce are premises of `kernel/kernel/random.tkb`, not of this path; other faulting destinations |
| fstat and newfstatat | `linux_stat_write`, the architecture's (`kernel/arch/@/kernel/user_stat.tkb`), stores every field of its packed `struct LinuxStat` in a local and passes the record's bytes to `copy_to_user` after a checked range of its size. The compiler refuses the byte view while a field is uninitialized, and a packed record has no byte outside its fields (#2708) | The offsets are Linux's (held by `static_assert`, whose numbers `scripts/buildcheck_user_abi_linux.py` compares with arm64's installed `asm/stat.h` in `make linuxbuild`); destination mapping and faults |
| `/dev/zero` reads | The shared segment path checks the entire user destination and writes constant zero through `user_zero_fill` after COW resolution. Zero-length reads write nothing. The nested exec fixture checks eight zero bytes and eight untouched tail bytes through duplicated and inherited descriptors on both targets | Destination mapping, COW, and the PAN window remain the same premises as for other zero-fill paths; this fixture covers a short successful read |
| UART reads | A run-guarded pop returns a scalar byte and a delimiter flag. The syscall checks pending input under the same guard before exporting the scalar. The byte and mark arrays are part of the zeroed terminal BSS frames in both links | Queue cursor and canonical-mode publication must ensure the selected byte represents current input. The scalar type and BSS zeroing establish no ring freshness claim |
| user_write_byte/u16/u32/u64 and user_zero_fill | Typed scalar inputs or constant zero; range/COW checks and access windows | Individual store offsets, ABI padding and untouched caller bytes |
| Fresh user pages, including exec/stack and COW copies | [User page publication](PAGE_PUBLICATION.md) checks full initialization of the incoming `PageOwner` at `address_space_map_page` | Allocator and frame identity, COW source lifetime, descriptor visibility and TLB ordering |
| Signal frames on the ordinary or alternate user stack | `signal_handler_enter` uses the common `syscall_signal_frame_write` to clear the checked 4688-byte user span and store the ABI fields (the saved registers through the architecture's `signal_context_write`) before installing the handler's SP and PC. Successful ordinary and alternate-stack fixtures check the FPSIMD terminator, the 3560-byte reserved suffix and `uc_stack` padding | Unsuccessful writes are outside these fixtures; destination mapping, COW and the user access window remain premises. arm64's `SIGFRAME_*` offsets and values are compared with its installed uapi headers in `make linuxbuild` (#2739); the riscv frame's are compared with nothing |
| Retained fork/COW mappings and shared backing | Existing-page reference paths | Reference and teardown lifetimes |
| Raw/assembly/device output paths | Named mint files and external contracts | Audit bypasses of the typed entry set; confinement is not initialization proof |

The normal QEMU and RPi5 call graphs agree on 73 direct edges into
`user_write_byte`, `user_write_byte_in_range`, `user_write_u16`,
`user_write_u32`, `user_write_u64` and `user_zero_fill`, with no
function-value references to these entries. The inventory includes
boot-only writes from `kernel_syscall_subset_probe`,
`syscall_vectored_connected_read_probe` and
`syscall_vectored_prefix_wait_probe`, as well as the root-isolation
fixture described below. Three are `syscall_statx_write`'s, which clears the
checked 256-byte span before its fields and runs on riscv32 only, and one is
the odd last word of a riscv32 descriptor set (`syscall_select_set_write`). One
is the offset that `copy_file_range` and `splice` store back (#2659). The graph deduplicates calls from the same
function to the same writer. The kernel build compares this edge count,
the target agreement and the absence of value references with both
graphs; it does not check the dispatcher arm tally below. The ordinary dispatcher has three direct
write calls in two syscall arms: getcpu's two
32-bit stores and sched_getaffinity's user word (#2578). getcwd (#2630), clock_gettime, sysinfo
(#2091), rt_sigprocmask (#2561), rt_sigpending (#2604), wait4 and waitid (#1563) write in functions
of their own.
GitHub issue #1563: rt_sigaction's old-action copy-out moved into
`syscall_sigaction_write`, which stores through the user-ABI word writer
`user_write_word` (itself a `user_write_u32`/`user_write_u64` caller);
`itimer_write_value` and `syscall_sigaltstack` store through
`user_write_word` as well, and so do sysinfo's uptime and memory fields,
getrusage's times and statfs's fields that are words. llseek's loff_t result (ilp32) is stored by
`syscall_seek_result` through `user_write_u64`.
This source count excludes writers reached through helper calls, including
delivery to a resumed wait4 caller.

For the five scratch-backed paths in this table,
`owned_by(SyscallSlot.index, 1)` ties the staging buffer and copy source to
the same live slot borrow. Procfs and ext2 reads export a producer's
initialized prefix through `copy_to_user_span`. Syslog, prlimit64 and
uname pass their initialized views directly to `copy_to_user` before
releasing the slot. Each uname producer initializes the full 65-byte
field before the six-field view is exported.
The maintained compiler controls exercise a live slot's local view and
reject a different selector or borrowed slot, a wrong token type, a
contract on a consuming parameter, and a read without initialization in
the call.
[Syscall scratch evidence](SYSCALL_SCRATCH_SPACE.md) records the paired
builds. Physical slot exclusion depends on the acquire compare-exchange
and release store. Destination mapping, COW and the PAN access window
retain the premises of the common copy-out boundary.

The signal-frame writer clears the checked 4688-byte destination before
storing the populated fields. Ordinary and alternate-stack delivery use
the same writer. In the ordinary signal-boundary fixture, the handler
verifies that all 3560 prefilled bytes after the FPSIMD terminator are zero.
The fixture also checks the terminator and `uc_stack` padding. The
Takibi alternate-stack fixture prefills the destination and verifies the
same terminator, suffix and padding after successful `SA_ONSTACK`
delivery. The Linux comparison checks defined ABI fields. Unsuccessful writes are
outside both fixtures.
The ordinary EL0 fixture adds 44 executable bytes and keeps its mapped
extent and stack reservation. The alternate-stack check adds 288
executable bytes and one mapped executable page to the EL0 fixture. The
existing 16 KiB alternate stack and its caller's frame are unchanged;
the verifier has a 48-byte frame. In the normal links, QEMU's kernel
ELF is byte-identical. The packed RPi5 ext2 image grows by 317 bytes
and linked RPi5 read-only data grows by 320 bytes, with the kernel
executable, data and BSS section sizes and usable RAM start unchanged.
Extending the alternate-stack check to include the terminator changes
one byte in the EL0 ELF against `d28290120`. The payload and raw and
packed fixture sizes are unchanged. The QEMU kernel ELF is byte-identical.
The RPi5 fixture contents change with the same linked section sizes and
first usable RAM address.

Both normal kernel links validate the complete resolved PAN open and close
leaves before using the compiler's narrow write-frame assumption in a
kernel artifact. Each leaf must be a strong defined function containing
exactly its expected PAN write and return. The check establishes the
absence of a memory-writing instruction in those two leaves. Destination
mapping and COW retain their own premises.

One function opens and closes the window, `user_access_copy`, around the one
assembly leaf that touches user memory, `user_copy`. Its one caller,
`user_access_once`, serves `user_transfer`, which handles a fault of the leaf:
the page is made to allow the access, or the accessor reports a fault (#2372).
It serves the two futex accessors too, which make one try under the process-run
lock and answer false (#2374). The compiler caller policy holds the leaf and
its wrapper to one caller each.
The resolved QEMU and RPi5 graphs agree on all eight direct
`user_transfer` callers, with no function-value references to it.
Five callers read userspace. The three writers are `copy_to_user`,
`user_write_field` and `user_zero_fill`. The scalar writers reach it through
`user_write_field`, and one of the readers is a boot probe.
The kernel build compares these counts and writer names with both graphs.
The fixed-width stores take scalar values, so they export no aggregate
padding. The 16-bit helper emits two byte stores derived from one scalar.
The private byte-store leaf is called by the checked byte writer and by
the boot root-isolation fixture. The window inventory covers direct EL1
access through PAN. The publication and raw-authority audits account
separately for writes through kernel mappings of physical frames.

Both compiler graphs resolve two direct callers of the private
`address_space_pte_write`. The fresh-page path is
`address_space_map_page`, the sole caller of `page_mapping_install`.
The other caller installs a frame whose new mapping reference was
retained first. It consumes an erased linear view indexed by the
physical frame, or drops that reference on failure.

For ordinary nonzero updates, the fresh and retained entries mint a
[leaf installation permit](PAGE_PUBLICATION.md#user-payload-entry-coverage)
indexed by root storage, backing address and generation, virtual page,
and descriptor. The compiler checks agreement of all five indices and
affine consumption at the updater. Resolved caller checks confine the
mint and the low-level updater to their reviewed callers. The number of
mints inside those bodies, the L3 and ASID correspondence to the live
root, and physical table visibility remain reviewed premises.

Shared-mark, reprotection and single-reference COW use the separate
permission entry. It reads the current leaf and preserves its frame
address. The syscall reprotection path first populates the range and
checks the page class. The caller policy names these paths. The managed COW copy leaf borrows the
existing mapping loan and requires the old PTE descriptor value used
as the loan's static index. It masks that descriptor to obtain the
physical source. The sole caller checks that the page is managed.
The fresh destination still goes through checked publication. Physical
alias identity, scheduler exclusion of other software walkers on the
running-root path, external writes and the meaning of the reference
increment remain trusted premises.

Ordinary clone and the COW boot probe are the two direct callers
that obtain a retained mapping view. The ceiling probe exercises
the underlying count check without producing a publication view
from its fixture counts. Both normal graphs resolve five callers
of physical mapping release, with no function-value references.
Leaf clear and whole-root teardown release after clearing the old
PTE. Copying COW and zero replacement release only after successful
publication. The remaining caller releases the unused reference
when retained publication fails. Clone rollback clears any child
leaves already installed.

When changing a nonzero old PTE, both linked kernels clear it before
the leaf invalidation sequence for a nonzero ASID (DSB ISHST, TLBI
VAE1IS, DSB ISH, ISB). ASID zero denotes an unassigned backing and
takes the store barrier without a TLBI. The allocator keeps one pool
guard across decrement and last-reference reclamation. This evidence
identifies local ordering. Physical frame correspondence, remote
detachment, last-pin exclusion and hardware walker completion remain
premises.

The normal QEMU and RPi5 `rawderef.tsv` artifacts at `8fbe50ba6`
report ten direct raw store occurrences in nine maintained Takibi
functions on each target. Four are the PAN scalar and zero-fill leaves.
One writes a page table descriptor, which controls which frame becomes
visible to EL0. The remaining writes target kernel exception frames,
kernel stack poison, or an allocator probe run. These are source store
facts. Bulk copy-out uses an ordinary slice copy into a raw destination
view derived from the checked `UserWriteRange` after COW resolution.
Its source must carry the initialized-slice contract.

The ordinary link uses six handwritten assembly objects on each target.
The boot entry, context and FPSIMD probe objects contain stores for
bootstrap state, kernel stacks and saved frames, EL1 state, or one of
two caller-owned kernel outputs. The resume probe writes ten machine
words and the crash-frame reader writes four. Their wrappers declare
those extents, and the linked check verifies the four crash-frame stores.
The generated exception entries save on kernel stacks. The linked PAN
leaves change PAN and return without storing bytes. The reviewed
generated slice and protocol writes take their destination from the
caller's checked user range or backing owner. The linked assembly and raw
store inventory found no additional direct EL0 byte writer in this
population. Machine address correspondence remains an explicit premise
for the kernel store destinations and the user mapping paths.

For mapped output, `page_bytes` borrows the frame stored in a live
`PageOwner`, and the initial descriptor takes the numeric physical
address stored in that same owner. The two-target caller policy
confines `memory_map_frames` to bootstrap setup, the zero-length
bootstrap replacement, extent installation, and reclaim of a
transferred page or run. The PageFrame specialization checks alignment.
Extent installation keeps occupied and unavailable frames out of the
new free places. Allocation takes the singleton permission selected by
the physical address before constructing the owner. The fresh mapping
requires the full byte extent initialized in the current ownership
interval. A retained mapping spends a reference indexed by the frame
address without constructing another frame or another initialization
record. The [publication evidence](PAGE_PUBLICATION.md) records the
install and rollback routes.

The frame permission and the numeric physical address are separate
fields in the owner. Their correspondence, the disjointness and
exclusivity of admitted physical ranges, and safe reconstruction on
reclaim depend on the allocator, linker and platform. Remote detachment,
last-pin exclusion and hardware walker completion remain separate
premises.

The UART producer writes the byte, mark and column at the chosen head
before advancing it. The consumer reads the byte and mark at the tail
and suppresses EOF marks rather than exporting a byte. The ring's
ready-state and wraparound invariants govern which slot is current.
The linked QEMU and RPi5 images both put the three terminal frames in
BSS. Boot zeroing and a typed scalar output avoid an aggregate
uninitialized-byte copy; the guarded ring protocol supplies the
meaning of the byte.

The full Pipe read/consume proof is deferred. A first-span fault must
consume nothing, and a second-span fault after wraparound must consume
only the successful first span. The projected-lock and cursor-store checks
cover parts of this path. The prototypes left cursor continuity across
user mapping and COW unproved and were left out of the maintained kernel.

On RPi5, fixed-size USB READ(10) and READ CAPACITY(10) finish with a
checked destination only after the current receive reports the full byte
extent and the matching CSW reports a complete successful command. The linear receipt
holds the DMA CPU token until copy or discard. READ CAPACITY(10) decodes
the block size from its eight-byte local output after success. The aligned
receive placement, event fields, and cache assumptions are recorded in
[the READ(10) evidence](XHCI_READ10_SPACE.md).

TCP RX stores the checked initialized prefix with the frame owner, and
copyout borrows it in place. The bounded QEMU boot had identical pool
accounting in all 22 rows before and after this change. The frame remains
1528 bytes and the connection remains 192 bytes on both targets. The
16-byte packet value carries the slot and extent. Linked text grew by
400 bytes on QEMU and 456 bytes on RPi5. Linked data, BSS and usable RAM
boundaries were unchanged.

Both normal compiler graphs resolve five direct pooled-frame fill callers.
Ordinary calls cover local accept, routed handshake and in-order data,
the active receive's FIN-with-data path, and both ways the retained
receive falls back to copying. The parser bounds the IPv4 total length by
the reported frame length. These routes use a 20-byte TCP header and
take at most 1460 bytes from byte 54. The fallback from an unparked
retained ticket checks the available driver view again. The fifth
caller is the connected-read boot fixture. It seeds two known bytes,
checks the short readv result, and separately checks a successful prefix
before a would-block segment on the same connection.

The pooled packet starts with an empty prefix. Fill copies the input
slice into the frame it received and packages that owner with the slice
length. The compiler checks the initialized prefix at construction and
recovers it when the same packet yields the owner and length after
the protected `Place` transfer. Copyout checks offset and count against
that length, passes only the selected initialized range to
`copy_to_user_span`, and restores the same packet and length. Both normal
links agree on the fill loop, range tests and cursor update after success.
The extracted fill, copyout and restoration obligations pass the pinned
solver on both targets. The region-slot projection and physical
exclusion remain trusted. The driver's reported frame length, DMA
completion and cache visibility remain premises for the incoming bytes.

TCP can also keep the completed DMA buffer when the driver can spare
it. The queued ticket names the retained owner, and the read checks the
saved payload window against the driver's initialized view before
copyout. The compiler checks the requested span against the exact live
RX loan's readonly prefix. GEM uses the validated reported frame
extent. Virtio uses the device-reported total, with the same header
deducted from the extent and skipped in the buffer. The caller policy
confines owner construction to the actual RX completion function on
each target. A short read or destination fault restores the same owner.
The final read or close recycles the owner before releasing the handoff
reservation. Receives that cannot retain a buffer use the checked
pooled-frame path. The driver completion and cache transition remain
trusted premises for the initialized view.

The linked-space comparison against `52024d3d3` uses the normal images,
the compiler's structure layout, and the static stack-size tables. This
tracks the representation and copyout code without charging the retained
DMA payload to the short-lived receive owner.

| Measure | QEMU before / after | RPi5 before / after |
| --- | ---: | ---: |
| Executable text and readonly data, bytes | 935576 / 935776 | 4327856 / 4328544 |
| Writable data, bytes | 4672 / 4672 | 5648 / 5648 |
| BSS, bytes | 1351680 / 1351680 | 1847296 / 1847296 |
| First usable RAM address | 0x40230000 / 0x40230000 | 0x7e8000 / 0x7e8000 |
| Acquired packet owner, bytes | 56 / 48 | 48 / 40 |
| Retained owner and reading loan, bytes each | 32 / 32 | 32 / 32 |
| Retained read static stack frame, bytes | 144 / 144 | 144 / 144 |

The normal links inline the checked copy wrapper into the retained
read. The receiver's extent mint has a 32-byte static frame.
The bytes stored in either receive pool and the linked writable symbol
sizes are unchanged. The selected EL0 headroom and reservation frames
stay at 48 and 192 bytes respectively. The raw and compressed fixture
images are byte-identical.

QEMU reached the retained read body under a debugger, and the ordinary
network test passed the close with unread data. The bounded boot's 22
pool rows matched the prior build. Both targets kept 192-byte connections
and 1528-byte frames. The retained packet value is 6 bytes, and the
driver handoff occupies 56 bytes. Linked text grew by 3648 bytes on QEMU
and 2536 bytes on RPi5. Linked data grew by 8 bytes on each. BSS totals
and usable RAM boundaries were unchanged.

The ordinary COW write path carries the running process authority through
to the resolver. On the COW slow path, the resolver checks the active root
against the saved root slot, backing address and backing generation. The
copy and reference-count query borrow a lexical loan indexed by the root
slot, backing generation, table address, virtual page index and old PTE.
The compiler rejects annotated mapping release, table removal and scheduler
handoff operations while the loan is live. The loan ends before the
replacement is published, and the old mapping reference is released only
after publication succeeds. The same-root scheduler exclusion, hardware
descriptor visibility and TLB ordering remain premises.

In the bounded QEMU boot, all 22 pool accounting rows matched the version
before the COW change. The loan adds no per-page state. Linked text grew
by 1328 bytes on QEMU and 1264 bytes on RPi5. Data and usable RAM
boundaries were unchanged. The RPi5 BSS section started one page later
and was one page smaller, with unchanged sized data and BSS symbols.

Both normal kernel builds check the resolved callers of the physical PTE
read and its raw descriptor helper. Only the reviewed VM paths and stopped
crash translation read PTEs by physical table address. Raw descriptor
reads are limited to the architecture's PTE read, PTE update and L3 link
lookup. The L3 PTE read and update entries accept only a statically
proven index in 0 through 511. Callers establish this through a bounded
loop or the page-index remainder. This bounds the entry displacement
within one table page. The stopped crash path passes its existing
complete-stop witness and selected root into the VM entry. That entry
checks the backing generation and translates both captured virtual
addresses under the same borrow. The resolved caller policy confines the private raw L2
translation leaf to this path. The QEMU oops lane verified the UART
report and retained snapshot, including the faulting root's mapped
ELR page in its ordinary fault modes. Physical readability and
hardware page-table layout remain premises.

The platform writer for L1 device blocks accepts only a statically
bounded index in 0 through 511. The QEMU layout supplies a literal, and
the RPi5 layout supplies two bounded loops. The architecture still
trusts the physical backing address and the platform descriptor data.
The private raw descriptor reader and writer enforce the same index
bound. The fixed kernel and user L1 entries use platform constants.
The clear and identity-table builders use bounded loops.

Process kernel stacks use demand-mapped global aliases in the shared arena.
A linear bundle of seven independent page owners remains with the process
record or its one-entry cache. The first backing page anchors the alias. The
seven mapped pages cover the upper stack and poison band. The first virtual
page has no backing. Reap releases the backing only through the
existing generation-specific Reapable phase after physical stack departure.
Boot resets and unpublished allocation rollback use their existing admission
boundaries. Eviction invalidates shared translations before returning either
backing or an empty table to the allocator. A cache hit keeps the same alias
and edits no descriptor. A fresh stack L3 table enters publication
through an initialized page owner. See [User page publication](PAGE_PUBLICATION.md)
for its checked precondition and the architecture ordering.
The stopped virtual reader checks the alias PTEs,
while physical inspection retains its managed-RAM boundary.

Matched normal links against 56afa42c8 add 2960 bytes of text and read-only
data on QEMU and 3016 on RPi5, including the generation-checked boot probe. Writable data increases by 8 bytes on each.
Eight shared L2 pages occupy 32 KiB, and both usable RAM starts advance by
32 KiB. The QEMU BSS size increases by 32 KiB and the RPi5 BSS size by 28 KiB
because of linked alignment. Each held stack costs seven pages plus its
share of an on-demand L3 table, which covers a 2 MiB alias band. The linked
images measure the fixed reservation. The maintained four-vCPU QEMU boot
checked 24 concurrent aligned guarded runs, reused the same cached stack
address, and returned to its adjusted page baseline. At the page-allocator
walk it recorded 261584 managed pages and 2047 live pages. The deepest
sampled process stack used 8336 of 16384 bytes. Occupancy and fragmentation
remain workload dependent.

The process record's backing handle has two reviewed writers. Publication
zeroes a fresh region slot and records its address and generation. Release
tries to pin the named slot and clears the handle. A successful pin is
retired, with slot reuse deferred while another pin remains. Both normal
builds check the callers of publication, release and their shared setter.
The lifetime of the backing record is distinct from the lifetime of the
physical tables it names.

Process allocation rollback releases the root and backing through the
same root derived from the unpublished record's owner. The compiler
caller policy admits this entry only from the allocation routine.
The owner supplies record identity, and the allocation sequence supplies
the premise that the record is unpublished. The QEMU image-record and
FD-context refusal lanes both recover every live record and page after
root creation. Against 076bf40ab, linked text changes by +32 bytes on
QEMU and -32 bytes on RPi5. Data, BSS and usable RAM start stay fixed on
both targets.

The existing QEMU address-space-backing and address-space-root refusal
lanes cover earlier points in the same construction. A missing backing
record prevents table allocation. If the L2 allocation fails after L1
allocation, the source returns the L1 owner before propagating the
refusal. The root lane selects the allocation by order on the chosen
thread. Both lanes observe the refusal, restoration of the record and
page counts, and no reported double free. The unpublished-state premise
comes from the allocation sequence. The accounting has no per-page
physical identity witness.

The synthetic boot root acquisition releases its temporary root through
the existing process owner and a matching Running reservation. The
compiled controls accept a matching reservation and reject another
generation and Reapable state. The sole admitted caller holds a
synthetic reservation that has never been installed on a CPU. That
caller supplies the installation premise; Running alone does not.
Against the unpublished-root rollback change, linked text grows by
four bytes on each target, with data, BSS and usable RAM start fixed.

Ordinary reaping uses the outgoing stack release as a runtime ordering
boundary. On the successor path, the scheduler commits the successor's
root before selecting its saved frame or continuation. The return code
switches the physical stack before the landing publishes the outgoing
stack as unowned. On the no-successor path the idle-stack hook selects
the boot root before publishing that release under the run lock. Both
activations use the architecture's TTBR0 write followed by ISB. The
reaper takes an Exited, generation-matched record under the same lock
and checks that its stack is unowned before minting Reapable.
This ties the ordinary paths to the existing state and stack protocol.
The Reapable index itself carries record identity; software loans and
translation-walk completion depend on the caller and architecture
boundaries described here. The StackOwnership model requires an
unowned exited stack before Wait4Reap and models the idle-stack release,
with no TTBR0 or page-walk state. The reviewed QEMU and RPi5 links at
`0a5855a88` show DSB ISH, the TTBR0 write, and ISB before the outgoing
stack becomes unowned on the idle path and the successful successor
paths. The review covers the shared EL0/EL1 frame restore, ordinary
and busy-close landings, and the separate reader-drain landing. The
successor's root diagnostic runs after the release. This evidence
covers local instruction order. Runtime path reachability, remote
TTBR0 use, and page-walk completion remain outside its scope. On the
normal and debug links, the bulk L3 check requires a reachable unlink,
the direct descriptor writer followed by DSB ISHST, and a detached
handle store before scoped batch completion. The flush and owner return
take the same batch pointer, with the nonzero ASID path emitting
ASIDE1IS, DSB ISH and ISB. The compiler checks the read-only batch
borrow and index match. The source supplies the match between a
branch's hardware descriptor, its root backing and the stored owner.
The shared root-isolation fixture bulk releases an unactivated
ASID-zero root with a live read-only leaf. It preserves an explicit
leaf clear on the other root, accounts for sparse metadata chunks
during live use, and checks that both roots are dead and allocation
counts return to baseline. This observes reclamation in the fixture.
The existing QEMU exec-ENOMEM lane observes one Held L3 metadata slot
and forces refusal of the second reservation. At the same process's
pre-teardown ENOMEM return, the sparse slot states, chunk set and
physical-page credits match their preflight values. The old image
continues and a later unforced exec succeeds. The fixture leaves natural
concurrent pressure and rollback of newly grown chunks untested.
Real kernel compile controls also reject
calls to ordinary reap and allocation rollback with a live CowMappingLoan,
and accept ordinary reap after ending the loan. These exercise transitive
invalidation within one compiler-checked execution context. A different
CPU's software walker is outside that lexical check.

L1/L2 root initialization takes two indexed `PageOwner` borrows.
`mmu_init_root` derives the physical addresses from those owners. Its
private physical helper clears both tables, installs the initial entries
and executes DSB ISHST before the ordinary backing record is published
or the boot root is handed to secondary CPUs. Distinct pages and the
assignment of L1 and L2 roles rely on the two allocator acquisitions
and reviewed constructor paths. Physical mapping, descriptor semantics
and retirement remain separate premises.

On the ordinary reap path, the process-indexed linear phases carry the
checked root and backing snapshot through the table-retirement helper.
Image accounting borrows the retired root and the same process owner.
It reads the image handle from that owner's record, whose stored handle
still relies on the reviewed record-to-image association. The later
image record release derives its process slot and handle from that
owner before detaching the record and returning its mmap bitmap.
Backing release uses the root from the retirement phase. Ordinary record removal
requires a completion value produced after these helper calls. An
invalid, missing or non-live root follows the existing recovery path
without issuing that value. Recovery derives its root and image handle
from the same owner after borrowing the matching Reapable reservation.
Exec derives its image handle from the chosen current root's slot. The
shared teardown helper is private to those paths.
The phase sequence relies on exclusive
reaping, the checked live handle, and the existing transferred-page
ownership contract. The helpers return void, so physical reclamation
relies on their implementations. Remote TTBR0 use, last-pin ownership,
and hardware walk completion remain outside this type check.

The two models cover separate parts of reaping. StackOwnership checks
stack departure before reaping an Exited process, with two cores and two
or three processes. RecordLifetime checks locked record reads, exclusive
teardown and removal across slot reuse, with one record, one reader, and
two reapers. The model lane runs the finite configurations in TLC and
checks eight StackOwnership variants at Apalache lengths 6 to 8 and six
RecordLifetime variants at length 6. The action-map gate checks named
definitions and their body hashes across the combined QEMU and RPi5
call-graph tables. It requires a justification for each documented
omission. Reviewers confirm that mapped code still matches the model.
Trace replay checks the observed locked removal; it does not
observe reader loads or resource teardown. The models have separate
state spaces. Local root activation and table retirement ordering
remain scheduler and architecture premises.

Whole-table fixture resets use a separate path. The compiler caller
policy restricts table initialization to the PID wrap, process-table
and scheduler contention probes. Clear is limited to the boot workload
execution reset and scheduler probe. Clear selects the boot root
before retiring nonzero backing records. These rules restrict the
direct entries; quiescence still comes from the boot workload
sequencing. The allocator's mapping-reference ceiling probe retires
its synthetic root through the common probe slot teardown. Its
decoded-root adapter no longer calls the physical root release
directly. The normal linked text is 16 bytes smaller on QEMU and 32
bytes smaller on RPi5 than 6334b2310. Data, BSS and usable RAM start
are unchanged.

The common L3 lookup tests liveness and takes the L2 address from
one generation-checked backing snapshot. The linked QEMU and RPi5
functions each make one backing read on the live path, down from two.
Against b92584b65, this removes 16 text bytes on QEMU and keeps RPi5
text size fixed. The snapshot copies scalar metadata and makes no
claim about a physical table's lifetime after the backing pin ends.

Looking up, installing, and removing user L3 links use a statically
bounded L2 entry index in 0 through 511. Callers prove that range by
loop bounds or by checking the selected branch. The stopped translation
and PTE write paths retain their user-window checks and narrow the
computed branch at the call boundary. The owner-checked publisher
passes the narrowed index through to the architecture layer.

The L1 and L2 physical address and ASID projections likewise use one
backing snapshot for each live check and scalar read. The ordinary QEMU
and RPi5 objects each call the backing reader once per projection, down
from twice. Compared with the production source at `9e30e8aa5`, linked
text and read-only data shrink by 48 bytes on QEMU and 64 bytes on RPi5.
Initialized data, BSS and usable RAM start are unchanged. The scalar
results still rely on their callers to keep the corresponding root live.

The root-only user span walker is private. The compiler checks its
resolved callers against the two live-process range constructors and
five boot probe helpers. Ordinary callers use the typed range constructors
and the root-only probes have no general user-range result.

The compiled caller policy confines `user_probe_root_read_byte` and
`user_probe_root_write_byte` to `process_address_space_probe`. Each
helper holds its own `PreemptOff` span across activation and access.
The span ends before the outer fixture restores the boot root. The
fixture also performs separate temporary activations to check ASID
assignment. These parts of the fixture rely on its boot caller,
`kernel_test_common_probes`, running after
`kernel_process_execution_reset` closes local scheduling. The per-byte
span and the boot scheduling premise cover distinct intervals.

The mprotect syscall carries its existing running process witness into
the population, page classification and reprotection entries. Raw
classification and reprotection stay private to the memory module,
where the boot probes exercise explicit roots. Real QEMU source
controls accept a live task and reject each entry after the witness
has been consumed. This covers the call boundary; the existing boot
permission probe exercises the raw helper. A separate QEMU EL0 shell
probe mapped two pages, downgraded them to read-only, observed both
the stored byte and an untouched page's zero, and checked the refusal
to restore write permission. Both linked kernels have
four fewer text bytes than 8e5d07b13, with identical data, BSS and
usable RAM starts.

The mapped-page zero replacement used by `MADV_DONTNEED` takes the
live current-process witness and resolves the root inside the
replacement. The compiler accepts the real call while the witness is
live and rejects it after consumption. The page allocation, initialized
publication and old-reference release use the same order. Against
fa9e3c33d, linked text is unchanged on QEMU and grows by 32 bytes on
RPi5. Linked data, BSS and usable RAM start are unchanged.

The fresh anonymous `MAP_SHARED` path also retains the live current
process at the leaf-update entry. The address-space code checks the
span, resolves the root once and walks its existing writable PTEs.
Both production builds accept the real call. Substituting a bare root
at the same QEMU call site is rejected by the compiler. This checks
the authority at entry. Allocation, per-page update and failed-mapping
rollback keep their existing order.

Signal-frame stack growth enters the translation-fault code with the
live current-process witness. The explicit-root entry is file-private
and its checked caller list covers the current fault paths and the
clone-growth probe. Both target builds accept the production call, and
the QEMU compiler rejects replacing the witness with a bare root. The
translation-only wrapper is inlined. Both production ELFs are
byte-identical to the preceding MAP_SHARED revision, including the
IRQ-masked growth call sequence.

PID 1's resident-page accounting borrows its live
`ProcessCurrent[process, ProcessState::Running]` and resolves the root
within the walk. The compiled controls accept the call with a live
witness and reject it after consumption. This proves the entry condition
for that walk. Both normal kernel builds confine the copied-root PTE
reader to the reviewed current-process, image construction and boot
fixture callers. Freshness within each admitted caller depends on its
existing process or fixture lifetime boundary.

The lazy mmap population entry also borrows the running process.
User-range admission, shared mmap, madvise and mprotect resolve the
root through that entry. The raw-root population helper is private.
The raw mmap first-touch helper is also file-private and only the
shared translation-fault handler calls it. Ordinary fault admission
borrows the running process. The private translation handler also
serves the explicit-root boot probe.
The bitmap pin keeps the bitmap record live for the walk. Physical
table lifetime still relies on exclusive process execution and on the
scheduler and VM boundaries below. The returned root gives ordinary
range validation and madvise one root lookup. Shared mmap already
resolves a root to reserve its range and resolves it again when
populating the reservation. The linked read and write validation
functions each call the root lookup once on both targets. Linked text
grows by 12 bytes on QEMU and shrinks by 4 bytes on RPi5, with the
same data, BSS and usable RAM start.

The compiled caller policy confines the raw user-window scan to the
image window check. Only image teardown accounting and the boot HTTPd
mapping check may call that check. Image teardown itself is limited
to current-process exec and process reaping through the reaper's owner.
These checks constrain caller admission. Physical table lifetime still
depends on each caller's existing VM and scheduler boundary.

The fork walk derives its source from the constructing child's parent
handle. It validates that handle and resolves the parent root under the
run lock. Outside the lock, the ordinary clone worker borrows a linear
walk authority indexed by the root slot and backing generation. Its
private constructor relies on the sole ordinary caller deriving those
indices from that snapshot. The checker ties the walk to the particular
borrowed preemption span, so the caller must consume it before ending
that span. The permanent boot-root fixture creates its own local walk
and uses the same worker.

The parent stack stays on the cloning core, and the bounded `StackOwnership.CloneParentExclusive` invariant checks that no
peer can run or reserve that parent during construction. The bounded
`CloneParentWalk.WalkRootLive` invariant connects this exclusion to
ordinary root retirement for one parent root incarnation, three process
roles and two CPUs. Its fixed model reaches ordinary removal after clone
install and after rollback both before and after the first leaf
observation. The early-departure control violates the invariant. The
reviewed action map ties these steps, including the end of the walk on
success or failure, to the clone, scheduler and reaper code. The walk
type checks the local span lifetime. Cross-CPU exclusion still relies on
the modeled scheduler and reaper correspondence and covers a
representative parent software walk. Other walkers, descriptor contents and ordering,
reference counts, slot reuse and translation hardware remain outside
this model.

For an exiting task with a successor, the scheduler commits the
successor's root before selecting its saved frame or ordinary continuation.
The commit checks the prepared root slot, backing address and generation
against the successor's owner, then installs TTBR0 with the architecture
barriers. The landing hook clears the outgoing stack owner under the run
lock. With no successor, the idle landing installs the permanent boot
root before clearing that owner. Reaping takes the Exited record under the
same lock and requires its stack to be unowned.

The shared busy-pair view observes peer stack release before collection.
The compiler checks the activation inputs and the owner used for reap.
The order connecting those checks to TTBR0 follows from the scheduler
and architecture code. Bulk L3 retirement unlinks each table, completes
whole-ASID invalidation for an assigned ASID, and only then returns
that batch of table pages to the allocator.

The normal builds constrain the whole-process reset to the boot test
driver and its probes. The reset closes local scheduling, and table
clear installs the permanent boot root before releasing the records.
The secondary-start gate keeps peers from dispatching until the first
CPU 0 start after boot handoff. This supplies peer exclusion for the
fixture reset interval.

With the COW loan, resident accounting, fork parent lookup and root
span restriction included, the bounded QEMU boot matched all 22 pool
rows against the TCP and zero-device base. Linked text grew by 1460
bytes on QEMU and 1428 bytes on RPi5. Removing the saved PID 1 root
reduced data by 8 bytes on each target. RPi5 BSS fell by one page.
Usable RAM boundaries stayed unchanged.

Stopped crash translation borrows `MachineStopped` and checks backing and
table addresses before reading. The `WorldStop.NoUnstoppedRead` invariant
checks stop admission in the bounded model. The shared
[stopped-root boot probe](STOPPED_DIAGNOSTIC_AUTHORITY.md) uses a complete
stop to read usable unwind roots for every participating CPU across three
stop and release rounds on both platforms. Actual peer quiescence and the
visibility of page-table updates still rely on the stop and VM protocols.

The crash path copies the backing snapshot under nonblocking inspection
and drops the inspection before the L2 and L3 reads. The same complete
stop borrow encloses both the snapshot and the reads. The recorded
translation retains only the numeric address for later rendering.

Both initial exec stack builders clear the stack page, then write the
16-byte `AT_RANDOM` payload between the auxiliary vector and argument
strings. The vector points to the payload's user virtual address. Each
payload store checks its index, and an out-of-range index returns
`Invalid` before publication. The page uses the common full-initialization
mapping gate, with its existing allocator and architecture premises.
The payload bytes come from fixed patterns and provide no entropy.
The distro image and HTTPd loader views check static and dynamic stack
setup. The combined HTTPd boot fixture runs both builders in sequence on
one owned scratch page. For each builder it checks the `AT_RANDOM` tag,
the pointer to its full 16-byte extent and both eight-byte fixture words
before publication. It returns the page before the ordinary image map.

For a supported, nonempty `ppoll` descriptor array, the syscall checks
the writable span of all 8-byte `Pollfd` records. Each visited record
supplies a four-byte `fd` read and a four-byte read starting at `events`
that also spans `revents`. The result store writes only the two-byte
`revents` field. The `fd` and `events` bytes stay caller-owned and
unchanged. The ready count includes entries with nonzero reported events.
Earlier stores can remain visible if a later access faults or the call
blocks. A zero-descriptor call has no descriptor array output. Physical
access retains the common user-range and access-window premises. The shared
shell probe seeds both result bytes, then checks the exact two-byte writable
terminal result, the six unchanged input bytes and the sixteen unchanged
bytes immediately around the record.

For `getdents64`, fixed procfs entries, numeric procfs entries and ext2
entries all write the header fields, name bytes and trailing NUL directly
into the caller's buffer. A completed record contributes its eight-byte
aligned length, including up to seven alignment bytes after the NUL that
stay caller-owned and untouched. A pending record that does not fit in a
nonempty buffer is left unwritten. The call returns `EINVAL` if it has
written no records, or returns the completed prefix. A store fault can
leave part of the attempted record changed. Procfs PID enumeration and
ext2 exclude that record from any returned prefix. The affinity fixture
checks the fixed `takibi` entry's six padding bytes and the next byte
after the returned extent when it fits in the buffer. The initial EL0
fixture requests 32 bytes from ext2 `/etc` and checks the first 24-byte
record's length, dot name and NUL, with three unchanged alignment bytes
and an eight-byte unchanged suffix. The BusyBox `ls` and `ps` checks
exercise enumeration without inspecting raw padding.

The implemented `newfstatat` routes for procfs nodes and ext2
directories, applet links and files each validate a 128-byte result, zero
the full span, and write selected scalar fields directly into that span.
Success requires all the stores to report success, so padding and fields
without explicit values are zero. Lookup failures before output leave the
result untouched. A fault once output starts can leave earlier writes
visible. The BusyBox shell checks exercise pathname metadata such as
directory size. For regular ext2 files, the size and allocated 512-byte
sector count come from the same inode read while its table block remains
in the borrowed ext2 slot. The syscall passes those values directly to
the checked scalar writers. The extent guarantee relies on the checked
user range, the zero-fill loop and the scalar-store implementations.
The sector count relies on the ext2 inode layout and the retained slot
contents.

The kernel-only umask fixture checks mode, 20 reserved bytes, and eight
adjacent bytes on either side of the 128-byte result for two ext2 files,
an ext2 directory and the procfs root. It also checks the regular-file
size and sector count together. The empty file reports 0 bytes and 0
sectors, and the indirect-block fixture reports 13,312 bytes and 28
sectors. The applet link and faulting outputs are outside that check.
The kernel has no separate `fstat` dispatcher arm. Compared with the
preceding fixture,
linked EL0 text grows by 328 bytes within the same mapped pages.
The old 304-byte fixture frame becomes 176 bytes in the caller and
176 in the extent check. The QEMU kernel ELF is byte-identical. The
RPi5 link adds 128 bytes of embedded fixture data in its text accounting
without changing data, BSS or the start of usable RAM. The combined
lazy mmap admission and stat fixture changes add 12 linked text bytes
on QEMU and 132 on RPi5. Data, BSS, individual data/BSS symbol sizes,
and usable RAM starts remain unchanged in the combined comparison.

The `getresuid` and `getresgid` paths write real, effective and saved
IDs in order, each to a separately checked four-byte destination. A
fault on a later destination can leave earlier IDs written. The
credentials fixture checks all three values and the four untouched
bytes after each ID for both calls. It also checks `getresuid` with
an invalid first pointer. Faulting later destinations are untested.

On success, `pipe2` writes two four-byte descriptors and
`clock_gettime` writes two eight-byte timespec fields. Both check the
entire result span before writing. A failed store can leave earlier
writes visible. On a store fault `pipe2` also closes both descriptors.
The pipe wrap fixture uses both descriptors and checks eight untouched
bytes on either side of the pair. For realtime and monotonic clocks,
the clock fixture reads both fields and checks eight untouched bytes
on either side of the result.
Neither fixture checks partial-store behavior.

`accept`, `accept4` and `getpeername` write the peer address through
`syscall_write_sockaddr` (#1794, #1864). It reads the caller's
four-byte capacity, rejects a negative Linux capacity, copies at most
that many bytes of the address (16 for `AF_INET`, 28 for `AF_INET6`) into a
checked span, then writes the address's full length to the checked length
destination. A zero capacity skips address access. A length fault can follow a
successful address copy, and if the destinations overlap the length
store overwrites part of the address. `accept` skips both pointers for
a null address; `getpeername` does not. `getpeername` decides `EBADF`,
`ENOTSOCK` and `ENOTCONN` before either pointer is read. The EL0
payload checks accepted fd 5 at capacities 28, 6 and 0 against the
address accept reported, the untouched tail and length 16, plus the
listener's `ENOTCONN`, an unused descriptor's `EBADF` and fd 0's
untouched `ENOTSOCK`.

For `wait4`, a supplied status pointer receives one checked four-byte
status word when a child is delivered. The optional usage result is
cleared across a checked 144-byte span before waiting or reaping, so it
can change before the call returns a child. An invalid usage destination
fails before reaping. The successful child fixture checks the status,
all 144 usage bytes and both adjacent eight-byte canaries on Takibi.
The shared Linux payload checks the status, timeval bounds and canaries.

`getcwd` builds the pathname at the end of a path buffer that it zeroes
first, and one slice of that buffer, its NUL included, serves the capacity
check, the output span and the returned length (#2630). It returns `ERANGE`
for a smaller capacity before writing. The userspace file view checks the
error and untouched buffer at capacities zero and one, and the two
returned bytes and untouched tail at capacities two and eight.
`getcpu` writes its
optional four-byte CPU and node results separately, so failure of the
second write can leave the first visible. `sched_getaffinity` writes
one eight-byte mask and returns 8 even when the accepted buffer is
larger. The EL0 CPU fixture checks node zero and the reported CPU's
membership in the mask. It checks untouched words before, between and
after the CPU and node outputs. The affinity mask occupies an eight-byte
slice with eight untouched bytes checked on each side.

The `TIOCGWINSZ` ioctl clears its checked eight-byte reply and writes
the fixed row and column counts. The terminal fixture checks all eight
result bytes and eight untouched bytes on either side. `TCGETS` copies
all 36 settings bytes under the process-run lock. The terminal probe
checks four untouched bytes after its initial reply. The alias descriptor
probe starts each of its 36 reply bytes at the complement of the expected
byte and checks all 36 result bytes and eight untouched bytes on either side.
The UART read writes received bytes individually and counts them after
successful stores. Bytes after a successful read's returned extent stay
caller-owned. A failed store can leave earlier bytes visible. The raw peer
TTY fixture requests two bytes and requires one returned byte, with its
unreturned byte and both surrounding canaries unchanged.

For a requested old-stack result, `sigaltstack` clears its checked
24-byte destination and writes the stack address at offset 0, the
32-bit flags at 8, and the stack size at 16. On success, offsets 12
through 15 are therefore zero. The Linux-compatible query fixture
compares the three defined fields. The Takibi installed-stack query
also checks the four padding bytes against zero in a prefilled
24-byte result between two eight-byte sentinels. The alternate-stack
signal-frame check separately covers `uc_stack` padding in the delivered
frame. A failed old-stack write can follow a successful installation
of the new stack.

The old `rt_sigaction` result is a checked 32-byte span, cleared
before four scalar stores of handler, flags, restorer and mask. The
old action may be visible even when reading or validating a supplied
new action later fails. The peer terminal fixture queries the default
SIGTERM action, checks all 32 result bytes, and checks eight untouched
bytes on either side. The old `rt_sigprocmask` result is a single
checked 64-bit store, made before applying a requested new mask.
The existing peer affinity fixture queries the mask with a null new
mask. It checks the top result byte and eight untouched bytes on each
side of the eight-byte result.
`rt_sigtimedwait` rejects a nonnull siginfo pointer because it does
not produce that result.

Interrupted relative sleeps use a checked 16-byte span and write two
eight-byte values computed from the timer counter and frequency. The
signal-boundary fixture checks a remaining time for interrupted
`nanosleep` and relative `clock_nanosleep`, and checks that absolute
`clock_nanosleep` leaves its remaining-time pointer untouched. These
checks do not cover a partial destination fault.

The shared `getitimer` and `setitimer` output helper checks a
32-byte span and writes four eight-byte interval and remaining-time
fields. A write fault can leave earlier fields visible. The ordinary
timer fixture checks `getitimer` and the previous timer value returned
by `setitimer`. It checks eight untouched bytes on either side of the
32-byte result when reading an idle timer and when disarming a timer
with a previous-value output.

For statfs, [the syscall](../kernel/kernel/syscall.tkb) clears a checked
120-byte destination before writing typed 64-bit fields. The ext2 counts
and filesystem ID come from [a superblock read](../kernel/fs/ext2/ext2.tkb)
under the same borrowed ext2 slot. Their provenance depends on a successful
block read filling the slot and on the slot retaining those bytes through
decoding. The destination still depends on the common range, COW and PAN
boundaries. The [kernel-only EL0 fixture](../kernel/arch/arm64/kernel/user_payload.tkb)
checks that both replies overwrite their 32-byte reserved tail with zero.
For procfs it also checks that all 40 prefilled bytes of the five count
fields become zero.

For sysinfo, the dispatcher checks a writable 112-byte range for the
current process, zero-fills it, then overwrites uptime, totalram, freeram,
procs and mem_unit through the checked writers, requiring every write to
report success through the common COW and PAN access path.
The same view checks sysinfo. Its tracked memory fields replace the
prefilled pattern with allocator totals and unit 1, the untracked fields
and 104-byte tail are zero, and eight sentinel bytes on each side of the
112-byte result are preserved. For `getrusage(RUSAGE_SELF)`,
all 112 bytes after the two timevals overwrite a nonzero pattern with zero,
while eight sentinel bytes on each side of the 144-byte result are preserved.
These checks cover the observed fields, tails and extents. They do not add
any claim about uptime, CPU accounting, other fields, or faulting
destinations.

The existing successful `wait4` fixture checks all 144 bytes of Takibi's
zero-filled rusage output and eight adjacent canary bytes on each side.
The shared Linux fixture checks the canaries and its existing timeval
bounds. The zero-fill check describes the current Takibi result and makes
no claim about child accounting or fault and reap ordering.
The fixture frame grows from 352 to 368 bytes and its executable text
by 128 bytes, with the same mapped end. The normal QEMU kernel ELF is
byte-identical. The RPi5 linked text accounting grows by 16 bytes from
the embedded fixture, with the same kernel RAM reservation.

## Refreshed trust measurement

`make trustedbasecheck` passed on 2026-11-17. The depfile-derived inventory
reported 180 source files / 99,365 lines (RPi5 164 files, QEMU 143, EL0 test
payload 4), with 35 kernel Takibi files outside that union. It counted 115
explicit unsafe blocks / 139 enclosed lines, 454 raw-pointer casts and 108
extern function/symbol declarations. Production handwritten assembly was
34 files / 2,837 lines; generated assembly 15 / 1,125; fixture assembly
1 / 27. These syntactic counts describe review surfaces, not independent
premises or a proof strength.

The ledger report uses different scopes. Its source-wide unsafe count was
178, extern functions 74, and assembly lines 2,864. The
[trust ledger](TRUST_LEDGER.json) recorded 144 QEMU and 154 RPi5 build-derived
raw sites on 2026-11-11 (76 and 86 after excluding probe-linked evidence
files). The 2026-11-17 entry records 146 and 156 (78 and 88 under the same
exclusion). The two added sites on each target are the raw output-address
conversions in `el1_resume_probe_checked` and
`crash_snapshot_copy_leveled_frame`. The
[trusted base](../TRUSTED_BASE.md#explicit-trusted-boundaries) records the
assembly output and lifetime premises for these wrappers. The compiler
checks their Takibi callers against the wrapper contracts.

The ledger in published `e0ec95e88` retains the later counts. The normal
QEMU and RPi5 facts from the subsequent L3 neighbor check agree with the
ledger totals and the two sites in `user_entry_extern.tkb`. These are
counts of compiler-reported sites. Assembly stores and pointer lifetime
remain audited premises.

### Inventory at the published 2026-11-26 revision

The published revision 60f444e06 and archived build 0ea86103d have
identical production inputs. Both normal kernel objects and linked ELFs,
and the EL0 test payload object, had matching SHA-256 hashes when compared
with the publication build. The inventory below reads the archived
build's depfiles and compiler facts.

| Depfile-derived source inventory | Count |
| --- | ---: |
| Checked source union | 182 files, 101,595 lines |
| Normal QEMU kernel | 145 files |
| Normal RPi5 kernel | 166 files |
| EL0 test payload | 4 files |
| Kernel Takibi files outside that union | 35 files |
| Explicit unsafe blocks | 115 blocks, 139 enclosed lines |
| Raw pointer casts | 460 |
| Extern function or symbol declarations | 114 |
| Production handwritten assembly | 34 files, 2,991 lines |
| Generated assembly | 15 files, 1,125 lines |
| Fixture assembly | 1 file, 27 lines |

Normal compiler facts report 146 QEMU and 156 RPi5 raw sites. Excluding
the named evidence files leaves 78 and 88 in those same facts tables.
The filter describes source coverage within the normal builds; the
linked images also contain fixtures. The separate raw-dereference
budget check reports 2,400 plain and 3 I/O entries on QEMU, and 2,893
plain and 0 I/O entries on RPi5. Each check has its own accounting scope.

The later published revision `681c3871b` measures 184 files and 106,466
lines in the depfile union (147 QEMU, 168 RPi5, four EL0 payload files).
Its source inventory reports 116 explicit unsafe blocks, 462 raw pointer
casts and 116 extern declarations. The ledger report passes against both
normal builds. It records 146 QEMU and 157 RPi5 raw sites, or 78 and 89
under its production filter. The additional RPi5 site is the reviewed
setup-only xHCI address conversion next to the cache clean. Source
counts and compiler site counts describe different review surfaces.

The normal builds for published `3cc00c7fb` retain 146 QEMU and 157
RPi5 raw sites (78 and 89 under the same filter). Independent stack
backing adds 26 lines in the existing mint files. The QEMU build records
three additional initialization obligations, for 1,806 initialization
obligations out of 2,430 total. In published `9ce06b760`, both normal
builds pass the resolved caller checks for the backing anchor and the
seven-address projection. Those checks restrict which callers receive
addresses from the live backing owner. The identity-map correspondence
and correct mapping retirement remain reviewed premises.

For published `dfb94fe14`, the normal-build depfiles cover 184 files and
108,356 lines (147 QEMU, 168 RPi5 and four EL0 payload files, with overlap).
That source inventory includes 116 explicit unsafe blocks, 472 raw pointer
casts and 117 extern function or symbol declarations. The compiler facts
report 144 QEMU and 155 RPi5 raw sites, or 76 and 87 after excluding the
named probe-evidence files. The separate QEMU extraction inventory reports
2,435 obligations (603 range, 1,811 initialization and 21 region/overlay).
Each count describes the coverage of its own inventory.

No trust premise is retired or added by this document. Before making the
final scoped claim, complete each matrix row's source-backed controls,
export inventory, compiler/external trust justification, measured migration
costs and property-by-property Rust comparison. Any required new language
rule, runtime fallback or broader trust premise returns for a decision.

The scoped exec-metadata lifetime migration and its address/authority controls
are reviewed in [the measured lifetime report](EXEC_METADATA_LIFETIME_REVIEW_2026-11-17.md).
It extends the lifetime row above; it does not discharge the other rows or
turn the source-pinned initialization/export inventory into a universal proof.

Ordinary direct-helper lifetime inference and its termination, transfer and
cost controls are reviewed in [the inference report](INFERRED_REFERENCE_LIFETIMES_2026-11-17.md).
This closes the demonstrated unannotated reference-to-slice helper gap; it
does not establish general heap inference or discharge the remaining rows.
