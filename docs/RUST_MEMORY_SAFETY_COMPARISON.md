# Scoped memory-safety comparison with Rust 1.91.0

Rust controls reviewed on 2026-11-19 at Takibi `6a364041f`. The Takibi
consumer evidence includes public `12381c671`. The fixed Rust
baseline is stable 1.91.0, compiler revision `f8297e351`. The comparison
covers ordinary safe Rust with `core`, safe APIs whose implementations
use unsafe operations, and the additional premises at raw kernel and
device boundaries. Safe clients rely on those implementations to uphold
validity, aliasing and lifetime requirements. [Rust validity and soundness][undefined] Each verdict applies only to the property and scope
in its row. Whole-kernel and whole-language equivalence are unresolved.
The comparison uses published source, recorded checks, and the small
controls below. It includes no performance or hardware measurements.

| Property | Scoped verdict | Remaining boundary |
| --- | --- | --- |
| Array and slice bounds | Comparable for valid ordinary arrays and slices. Rust indexing checks the bound and `get` reports failure explicitly. Takibi can require static discharge where the maintained build rejects residual traps, a static requirement beyond ordinary Rust indexing in that subcase. [Rust slice indexing][index] | Unsafe slice construction on either side still depends on live storage, extent and alignment. [Rust raw slices][raw-slice] |
| Initialization of typed locals | Comparable for ordinary typed locals. Rust checks definite initialization. Takibi checks the finite leaves or intervals it tracks, including complete counted fills. [Rust borrow checker][borrowck] | External writers, recycled storage and raw initialization assertions need separate evidence. [Rust `MaybeUninit`][uninit] |
| Padding and initialized prefixes | Stronger static check for the supported Takibi byte-view and count-dependent prefix contracts, compared with ordinary Rust typed initialization. A Rust value may contain uninitialized padding, including after a typed copy. Safe Rust can encode the output explicitly into initialized bytes or use a sound prefix abstraction. [Rust `MaybeUninit`][uninit] | The Takibi transfer rules and layout must preserve the claimed coverage. Published statfs, sysinfo, uname, prlimit64 and signal fixtures observe only their specified successful bytes or extent. TCP copyout checks the initialized prefix carried by either the pooled frame or the retained DMA owner. Complete export coverage remains unresolved. |
| Selected storage | Comparable for the demonstrated current-owner or same-slot case. Takibi checks the selected storage in supported lease paths, including the checked Pipe fields. A valid Rust typed value still needs the pool API's handle-to-object invariant. [Rust borrow checker][borrowck] | Slot mint freshness, exclusivity, physical correspondence and Pipe buffer contents across wrap and reuse are separate premises. |
| Representation and alignment | Comparable for ordinary typed values with checked construction. Rust access requires valid representations and alignment. Explicit representations supply documented layout guarantees for the selected type and target. [Rust validity][undefined] [Rust type layout][layout] | Padding initialization, ABI agreement, backend placement and physical memory mapping require separate evidence. Creating a Rust slice from a raw pointer assumes proper alignment, initialized elements and the full range inside one live allocation. [Rust raw slices][raw-slice] |
| Aliasing, frames and provenance | Takibi's checked direct-call separation and bounded concrete heap checks cover fewer cases than ordinary safe Rust borrowing. Raw-pointer correspondence is unresolved. [Rust validity and aliasing][undefined] [Rust pointer contracts][pointers] | Supported Takibi facts are discarded after unknown writes. Stored and indirect aliases, integer round trips and hardware aliases require independent evidence. Rust distinguishes strict and exposed provenance and leaves its exact aliasing rules unspecified. `UnsafeCell` permits mutation through shared references to its contents. Mutable-reference uniqueness and data-race obligations still apply. [Rust `UnsafeCell`][cell] |
| Lifetime and reclamation | Comparable for the demonstrated direct helpers and indexed owner-derived views under their named premises. General Takibi reclamation coverage remains narrower than the ordinary Rust ownership comparison. [Rust borrow checker][borrowck] | Legacy Takibi `@` contracts, shared backing and raw views need specific evidence. Either language depends on the correctness of custom allocators and unsafe abstractions. |
| Affine publication authority | For the ordinary nonzero leaf install, Takibi statically checks the root storage, backing address and generation, virtual page, descriptor, and one-shot use. A plain non-`Copy` Rust token alone gives move checking without encoding those identities. A safe Rust API can encode selected relationships in private types and borrows, with its construction and safety contracts. [Rust move checks][borrowck] | The [publication contract](PAGE_PUBLICATION.md) separates the affine check from mint counts, root exclusion, allocator and physical table identity, live ASIDs, raw writes and hardware completion. Takibi may drop the affine permit on refusal. Rust permits forgetting an owned value, so a wrapper must uphold safety even if its destructor never runs. [Rust `forget`][forget] |
| Reuse and freshness | General verdict unresolved. Ordinary Rust borrowing constrains live references to the owner lifetime. Takibi ties supported initialized byte facts to the current ownership interval and requires all 4096 bytes at fresh user page publication. [Rust borrow checker][borrowck] | The COW copy blocks a conflicting local retirement while its existing old-PTE loan lives. The clone parent walk is tied to its borrowed preemption span, and ordinary reap checks the phase order for the same root snapshot. Independent cross-CPU exclusion relies on the bounded model and reviewed runtime correspondence. |
| Concurrency and preemption | Takibi checks selected guard identities, with narrower coverage than ordinary safe Rust thread sharing and transfer under sound abstractions. Model checks give additional finite evidence for named kernel protocols. [Rust `Send` and `Sync`][send-sync] | Rust safety depends on sound `Send` and `Sync` implementations and on guarded access actually synchronizing. Takibi guard minting, physical exclusion, interrupts, preemption and reclamation carry their own premises. |
| Atomic protocols | Whole-protocol ordering remains unresolved. Rust exposes explicit atomic orderings and forbids data races. Relaxed access supplies atomicity for that access, with no ordering of other memory. Takibi's selected model and linked instruction checks cover their stated actions and bounds. [Rust atomic memory model][atomic] [Rust orderings][ordering] | Either implementation must justify synchronization, object lifetime, absence of conflicting accesses, compiler lowering and the hardware ordering on which the protocol depends. |
| Devices, assembly and visibility | Integrated behavior remains unresolved on both sides. Takibi checks selected ownership and completion lengths, including modern virtio block completion. Rust volatile operations supply no thread synchronization. Rust inline assembly has programmer obligations for declared effects, registers and the ABI. [Rust volatile operations][volatile] [Rust assembly rules][asm] | Physical completion, descriptor and buffer correspondence, DMA and cache ordering, walker visibility and cross-core instruction first use require evidence beyond initialized CPU-visible storage. Either implementation relies on its audited device primitives and assembly. |
| Independent checking | Takibi has an independent check for selected extracted arithmetic and finite obligations beyond the ordinary rustc comparison. | This evidence depends on correct extraction and cannot validate an arbitrary supplied premise. Optional Rust model checking and interpretation tools are outside this baseline. |

The [contract inventory](MEMORY_SAFETY_CONTRACT.md) describes Takibi's
consumer coverage and premises. [User page publication](PAGE_PUBLICATION.md)
distinguishes fresh destination initialization from retained mappings and
physical visibility. The [trusted base](../TRUSTED_BASE.md) and [model
correspondence](../kernel/models/README.md) state the compiler and bounded
protocol evidence limits. The pooled TCP path bounds the copy by the
initialized prefix carried with its packet owner. Retained DMA TCP
reads check the copied interval against the initialized prefix of the
same borrowed RX owner. Both normal kernel builds emit the caller
initialization obligations for that interval. The driver certificate
takes the observed device length, descriptor-to-buffer correspondence,
DMA completion and cache visibility as premises. A Rust abstraction
that exposes the result as an initialized slice likewise relies on its
construction boundary to establish which bytes the device wrote.

For ordinary reaping, Takibi's process-indexed linear phases carry a
checked root and backing snapshot through table retirement. Backing
release uses that same root, and ordinary record removal requires the
completion value produced after both helpers. Image accounting borrows
the owner of the retired generation. Both reap outcomes derive the slot
and handle for FD and image record release from their process owner.
Recovery borrows a Reapable reservation of the same generation and
uses its existing cleanup path. The checked local sequence relies on
exclusive reaping, the correspondence of stored handles to their
records and the transferred-page ownership contract. Physical
reclamation depends on the helper bodies.

The ordinary clone parent walk borrows its actual preemption span. The
compiler accepts closing an unrelated span with the same type index
and rejects closing the borrowed span before the walk ends. The
bounded `CloneParentWalk.WalkRootLive` check relates that walk to
ordinary reaping for one parent root incarnation, three process roles
and two CPUs. The invariant relies on the reviewed action
correspondence. The private walk mint's root/index correspondence,
physical frame identity, exclusion of other peer software walks,
remote TTBR0 use, last-pin ownership and hardware table-walk
completion remain separate premises.

## Small compiler controls

Rust 1.91.0 rejected an uninitialized local read (E0381) and a borrow
used after its local owner went out of scope (E0597). Two safe Rust
programs ran successfully. One used `split_at_mut` to write to disjoint
parts of an array. The other encoded a record explicitly into eight
initialized bytes, leaving the three reserved bytes zero.

In optimized x86-64 objects, Rust's eight-element array lookup with a
plain `usize` index retained a bounds check and panic path. A private
`u8` newtype with a checked constructor still retained that path in
the separately inspected lookup. Combining construction and lookup in
one function preserved the input range check and eliminated the separate
indexing panic. An eight-variant `repr(u8)` enum produced a lookup with
no bounds check. Takibi accepted the lookup with a `{0..<8 as usize}`
parameter and emitted no bounds check. The plain `usize` Takibi variant
was rejected under the default trap policy. These controls compare
specific encodings and generated code, with no timing or broader
inference verdict.

Rust baseline sources are pinned to the [1.91.0 release][release].

[release]: https://github.com/rust-lang/rust/releases/tag/1.91.0
[index]: https://github.com/rust-lang/rust/blob/1.91.0/library/core/src/slice/index.rs
[raw-slice]: https://github.com/rust-lang/rust/blob/1.91.0/library/core/src/slice/raw.rs
[uninit]: https://github.com/rust-lang/rust/blob/1.91.0/library/core/src/mem/maybe_uninit.rs
[borrowck]: https://github.com/rust-lang/rust/blob/1.91.0/compiler/rustc_borrowck/src/lib.rs
[pointers]: https://github.com/rust-lang/rust/blob/1.91.0/library/core/src/ptr/mod.rs
[undefined]: https://doc.rust-lang.org/1.91.0/reference/behavior-considered-undefined.html
[layout]: https://doc.rust-lang.org/1.91.0/reference/type-layout.html
[cell]: https://doc.rust-lang.org/1.91.0/core/cell/struct.UnsafeCell.html
[forget]: https://doc.rust-lang.org/1.91.0/core/mem/fn.forget.html
[send-sync]: https://doc.rust-lang.org/1.91.0/nomicon/send-and-sync.html
[atomic]: https://doc.rust-lang.org/1.91.0/core/sync/atomic/index.html
[ordering]: https://doc.rust-lang.org/1.91.0/core/sync/atomic/enum.Ordering.html
[volatile]: https://doc.rust-lang.org/1.91.0/core/ptr/fn.read_volatile.html
[asm]: https://doc.rust-lang.org/1.91.0/reference/inline-assembly.html
