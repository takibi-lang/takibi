# Takibi Kernel Safety and Trusted Base

This document states what a successful Takibi kernel build establishes, what
is checked only at runtime, and what remains trusted. It is an engineering
contract, not a mechanized proof or a claim of general memory safety.

The compiler and kernel live in one repository, so actionable ambiguity is
normally a compile error rather than a warning. A successful build is intended
to be a usable result, not a result that depends on somebody reading advisory
diagnostics. This does not imply that every possible kernel fault is currently
expressible or rejected by the type system.

The source-pinned property/premise matrix and initialization acceptance
re-audit are in [the scoped inventory](docs/MEMORY_SAFETY_CONTRACT.md). It
separates language-subset obligations from maintained-kernel build evidence;
unresolved obligations there are not additional trusted exemptions.

## Six outcomes

| Outcome | Meaning |
| --- | --- |
| Static rejection | Parsing, typing, ownership, effect, exhaustiveness, or an enabled build policy rejects the program. No executable is produced. |
| Generated runtime check | The compiler accepts the program but emits a check whose failure calls `llvm.trap`. This is development-time containment, not the finished form of kernel code. |
| Explicit invariant stop | A kernel stop contains a detected failure of a trusted premise and provides diagnostic evidence. Its assurance is limited to containment and diagnosis. The [stop-site inventory](scripts/invariant_stop_sites.tsv) records the classified call sites and their counts, which the build checks. |
| Bounded model check | A TLA+ model under `kernel/models/` checks a protocol's design over a bounded state space (`make modelcheck`). A pass is evidence for the design within those bounds, not a proof. It says something about the code only through a stated tie. Every model maps each action to the functions it abstracts, and a review stamp fails the build when those functions change. `StackOwnership.tla` is also replayed against a window of real runs on every kernel lane. `kernel/models/README.md` states each model's tie and how narrow a pass is. |
| Explicit trusted boundary | An `unsafe` block, raw pointer, MMIO operation, DMA/cache operation, extern declaration, ABI bridge, or assembly file relies on a locally reviewed assumption the checker cannot establish. |
| Outside the language model | Toolchain correctness, hardware behavior, concurrency protocols with no model, resource exhaustion, and other facts described below are not proved by Takibi. |

These are levels of assurance, and the project states each guarantee at its
real level. It aims to move defect classes toward static rejection at low
annotation cost (`README.md`, "Lightweight by design"). It does not raise a
bounded model check to the level of a proof by calling it one.

## What the compiler checks

Privacy modules (#1008, D52) widen `private` from a file to the files
that a module root lists, such as `kernel/arch/arm64/arch.tkb`. The
compiler checks membership in both directions. Who may join is trusted:
adding a file to a root admits that file to every private of the module,
so an edit to a root is a review in the same way as an edit to a raw-mint
list. The `arch` module keeps the AArch64 descriptor and syndrome
encodings `private const` (#1649).

A declaration without a body states an interface that every implementation
must state too (#2209). It holds the effects, clauses and ownership modes of
the `kernel/arch/@/mm` operations equal on both architectures. Which
operations are declared, and that a body does what its signature states,
remain trusted.

Guarded field declarations bind each protected field to a lock identity.
Direct field operations require the matching guard; aggregate value transfers,
whole-value stores, typed bulk operations and byte views cannot bypass that
requirement through enclosing records or arrays. Taking the address of an
unprotected enclosing record does not itself read its protected payload.
The guard mint and actual mutual exclusion remain trusted. Static/fresh
literal initialization is distinct from copying existing protected storage.
Raw-byte initialization such as `region_slot_zero` is still an explicit
unsafe boundary: freshness, absence of published aliases and correct ordering
before publication are assumptions of that API, not consequences of `&mut`
or a lock-identity SMT query. These rules do not constitute a complete
memory model or a proof of race freedom.

`no_copy` storage also rejects typed bulk operations and whole-container byte
views, including while a lock guard is held. This prevents a `LockedCell`'s
private payload and lock word being accessed through the enclosing container.
A raw-pointer reinterpretation that erases no_copy or guarded_by protection
requires an explicit unsafe boundary; otherwise a byte-pointer cast could
silently bypass the typed bulk gate. A guard-derived accessor may still
expose an ordinary payload's bytes within
its lifetime; the payload's representation restrictions apply independently.
The native intrusive-pool initializer explicitly trusts that its input is
unpublished storage without a live guard or usable alias. Its raw lock-byte
initialization is confined to that unsafe boundary; no freshness proof is
inferred from `&mut`. Arbitrary unsafe raw-pointer operations remain trusted.

Refined integers carry a half-open interval and a concrete representation
type. The checker proves only the interval facts supported by its documented
flow and arithmetic rules. Proven array and slice indices need no runtime
bounds check. An unrefined or insufficiently narrowed index generates a check
under `--allow-trap` and is rejected by default.

Slices carry a pointer and a minimum length. Checked indexing and subslicing
use that length evidence. Conversion to a raw pointer discards the length and
moves subsequent validity, bounds, alignment, lifetime, and aliasing arguments
into the trusted boundary.

Affine values cannot be duplicated; linear values must additionally be
consumed. Static owner indices prevent an owner for one resource instance from
being substituted for another, and indexed views/borrows preserve the
relationships described in `SPEC.md`. These checks are path-sensitive within
the supported control-flow model. They are not a general lifetime or
separation-logic proof, do not infer arbitrary heap shapes, and do not prove
that an external resource constructor actually owns the hardware resource it
claims. A slot-owned global's selector needs a live token at each use,
including inside a larger place. The token mint still establishes that live
tokens select distinct slots.

Effects constrain control flow. `may_block` propagates through resolved calls,
including calls evaluated while resolving an indexed place or a slice base.
Interrupt and exception roots reject reachable blocking operations. Function
pointer effect rows constrain indirect calls. `unsafe` marks a function that
contains a local trusted operation, and whole-program unsafe reachability can
be forbidden. Extern effect declarations are trusted because their bodies are
unavailable. Effects do not prove lock correctness, interrupt latency, or
hardware progress.

Closed variants provide exhaustive matching, and `must_use variant` prevents a
fallible result from being silently discarded. These rules establish handling
of the declared cases, not correctness of the code inside each arm.

`SPEC.md` is the normative language reference for all of these mechanisms.

## Build policy flags

By default the compiler rejects a compilation when it would otherwise emit
one of its recorded runtime trap checks, including unproved checked indexing,
checked refined casts, and exhaustive-enum casts. The decision is made from
type-checker/code-generator evidence rather than optimizer output. Success
therefore means that no such compiler-recorded trap site remains in the
compiled Takibi source set.

It does not inspect raw-pointer accesses, handwritten assembly, extern
implementations, arbitrary LLVM behavior, or hardware exceptions. It cannot
promise that the CPU will never fault. The maintained kernel targets retain
this default in normal and debug builds. `make trustedbasecheck` recovers
the exact source union from the emitted depfiles.

`--forbid-unsafe` rejects a whole program when an unsafe effect is reachable.
It is stronger than merely requiring each local `unsafe` block to be necessary
and explicitly annotated. It still cannot inspect assembly or an extern body.
The maintained kernel deliberately does not use this flag: low-level boot,
MMIO, DMA, and context-switching code still require reviewed unsafe sites.

`--confine-raw-authority` confines type-checked raw dereferences,
raw-field reference mints, local unsafe assertions and calls of
`region_bytes_assume` to explicitly declared mint files (`--raw-mint-file`).
Both maintained kernels build with it; their list is `kernel/RAW_MINT_FILES`.
Its narrow kinds of entry (#2137) let a file mark one thing and nothing else:
`extern <file>` (`--extern-call-file`) calls of extern functions,
`call <file>` (`--unsafe-call-file`) calls of an `unsafe fn` or of a built-in
that counts as one, and `authority <file>` (`--authority-mint-file`) literals that make an authority to
access memory. The compiler derives which types are authorities and lists the
literals (`--facts mints.tsv`).
The list is a ratchet the compiler enforces: an entry that does not exist, or
that this compilation reads and that holds no counted site, is rejected (a
file only the other target compiles is skipped). `--facts rawsites.tsv`
writes per-file site counts, and `make raw-site-counts` prints both kernels'.
Both kernels' source signatures show no public raw pointer return from
the mint files. `scripts/buildcheck_frame_api.py` permits six reviewed
address-like `usize` exports. Two expose trap-frame locations for the
exception ABI, with `frame_ref_address` also used in stack checks and
reporting. Two carry DMA bus addresses into device descriptors, and one
exposes a DMA span's CPU physical address to stopped diagnosis.
The remaining export, `mmu_user_l3_physical`, returns the L3 table address
to the reviewed VM and diagnostic callers. The check uses return types
and address-like function names. Public fields, variant payloads and
numeric addresses with other names are outside its coverage.
Calling a mint does not grant the caller raw access. Authority-indexed reference
returns carry the existing local loan checks into ordinary field consumers;
raw-to-reference conversion is an unsafe assertion within the mint boundary.
The compiler's generated region primitives retain their explicit trusted source.
Header overlays (`bytes as &mut TcpHdr`, SPEC.md "Non-Raw Reference
Types") replace raw wire-header pointers in the network code. The compiler
is trusted to decide that every byte pattern is a valid value of the header
(packed, no declared alignment, unrefined integer and byte-array fields
only) and that the slice's proven length covers it; the decision is
`overlay_invalid_reason` and the length check in lib/type_inf.ml. Since
#986 slice 2 the length half is re-checked by z3 from an obligation that
recounts the header's size from its field types (docs/RANGE_OBLIGATIONS.md),
so it leaves the base; the valid-bit-pattern half stays. The
older raw overlay, `bytes as *T`, and every other raw reinterpreting cast
(`*u8 as *T`, a literal address `as *T`) need `unsafe` when `T` holds a
field whose type claims more than its bytes -- refined, singleton, bool,
exhaustive enum, variant, reference (#772; lib/byte_claim.ml and
`check_raw_claim_needs_unsafe` in lib/type_inf.ml), or a struct with private
fields outside their file (#2987; SPEC.md, "Writing the bytes of a struct
with private fields", which also covers the header overlay). Under that
`unsafe`, the author vouches for the claim. Zero bytes are outside the
private-field part: `zero_fill` and a global without an initializer still
make such a value in any file (#2986). The reverse direction is checked too
(#794): a writable view (`*U`, `[]u8`) of a claim-carrying pointee needs
`unsafe`; a readonly `[]const u8` view does not invalidate value claims,
but both view modes reject protected no_copy/guarded_by storage. `zero_fill`
refuses a target whose all-zero pattern breaks a claim (`zero_invalid_reason`,
`byte_view_cast`). The compiler is trusted to compute the view's length from
the target layout (lib/llvm_gen.ml, checked against the proven minimum).
Region backing globals (`region let mut g: [T; N];`, SPEC.md built-in
region) are the only arrays `region_of`, `region_of_unlocked`,
`region_table_of` and
`region_table_lock` accept, and the compiler rejects every other use of such
a name in the program, so a claimed region is the only way to that storage.
What stays trusted: `region_bytes_assume`, which mints a region over any
address it is given (confined to the mint files above); the two
`region_of_unlocked` claims of `kernel/mm/page.tkb`, which
have no atomic step because they run before the MMU is on, on the one core
that is up (#2419); the built-in region
definitions the compiler generates -- among them the permanent table's
generation rule (#709): a slot freed in its last generation is retired, never
handed out again, so a generation is never issued twice; `region_free` and
`region_alloc` in lib/region_builtin.ml, checked at the boundary by
linux_user/region_table_retire through a test-only flag, not proved; that a
region pool's generation word on a 32-bit target is read only under the pool's
lock, under a pin or with the machine stopped (#2421), which
kernel/models/PoolGeneration.tla takes from reading lib/region_builtin.ml;
and references the name-based check
cannot see -- symbol names inside inline assembly strings and linker-script
symbol references -- which the check does not inspect.

The boot FDT reader `fdt_read_u8` (`kernel/boot/fdt.tkb`) mints a raw
byte pointer from the boot-supplied device tree address. The QEMU and
RPi5 entry code preserve the arm64 `x0` handoff in `boot_dtb_address`.
For an injected RPi5 boot, the firmware-facing JTAG stub checks the
header and copies the blob into its reserved window. The reader checks
offsets against the parser's extent and rejects address addition overflow.
The header and advertised blob extent must be physically backed, readable,
and live for the parser. The boot allocator excludes frames that overlap
the live blob. The QEMU FDT multibank lane exercises parsing and allocator
exclusion for its supplied blobs.

The normal kernel builds confine `memory_map_metadata_bytes` to
`page_allocator_apply_memory`. They confine `memory_map_frames` to
bootstrap frame setup, the empty region in runtime allocator setup,
discovered extent installation, and transferred-frame reclamation.
These caller checks also reject function-value references outside those paths.
The boot planner must select a valid metadata range inside discovered RAM
that excludes the live DTB and occupied bootstrap pages. Frame mints
depend on the physical base and count, the one-time handover of newly
admitted RAM, and the returned address identifying the frames whose
authority was transferred.

Shared-reference direct stores and writable field-address aliases are rejected,
including nested and explicitly dereferenced places. Slices derived from
shared-reference array fields retain readonly permission through aliases,
subslices and calls; a writable receiver or store is rejected. Authority-derived
array-field slices also retain their authority lifetime. These are separate
checks: lifetime tracking alone does not establish readonly permission. The
indexed-reference compiler tests cover both properties, including rejection
of retaining calls and uses after the authority is consumed.
This opt-in policy is file confinement, not proof of allocator metadata, physical
address validity, or mint lifetime claims. Extern and assembly bodies remain
separate boundaries. The maintained kernel's enabled flags and finite mint list
must state separately whether this policy is active there.

Without these flags, a program may contain generated traps or explicit unsafe
operations. That permissive mode is useful for early bring-up, but it is not
the maintained kernel's trap policy.

## Destructive record lifetime boundaries

The compiler rejects overlapping local authority-derived loans at
`record_mutates_<Authority>` calls, including wrappers and argument temporaries.
Unknown record identities and cross-authority aliases remain conservative.
The marker and its indexed authority contract erase; they add no runtime pin
or synchronization. Existing builtin pool pins retain their independent runtime
lifetime guarantee. Record mints, destructor footprint/completeness, and the
remote-free protocol remain trusted. This does not prove field-race exclusion.

A private `loan_transfer` boundary checks the original source-loan provenance
and binds the returned pointer to the destination authority. Both borrowed
authorities must share the return lifetime index. The assertion that the
destination actually protects the source allocation/domain remains trusted:
index equality alone cannot establish a physical lifetime relationship.
Existing source aliases do not transfer. The contract adds no runtime pin or
synchronization; ordinary call overhead depends on inlining.

## A saved frame outlives the guards

`FrameRef` is declared `outlives_guard` on arm64 and riscv32 (GitHub issue
#2596), so the compiler does not tie a FrameRef to a lock guard, neither one
that a call returns under a lent guard nor one that arrives as a parameter.
Trusted: that no lock is what keeps a FrameRef true. Its frame is resumed only
by whoever holds that process's scheduling, so it stays the same frame after a
guard is given up. Every mint's condition in `frame_ref.tkb` has to hold without
a lock.

## Returned guard loans and synchronous callbacks

The raw void `task_mutex_acquire_boot` leaf is confined by the compiled caller
map to `kernel_log_snapshot_take_boot`. That reviewed factory returns the
existing linear snapshot guard tied to its borrowed BootPhase; the raw leaf
alone does not extend that borrow after returning. No general caller may use
the leaf to evade the returned-guard lifetime contract. This explicit boot
entry spins. Ordinary TaskMutex acquisition is adaptive
(`task_mutex_acquire`, #638 R2): it spins while the task its lock word names
is on a CPU and otherwise registers, sets WAITERS and sleeps in place from
any process context (#1586). That the sleep returns as the same task is
trusted at one function, `kernel_process_sleep_in_place`
(`preserves_witness_ProcessCurrent`), and checked at run time by its
landing's fail-stop. Which task runs
where is read from per-CPU published owner tags, and that a published tag is
at most one switch stale without losing a wake is reviewed against
`kernel/models/TaskMutexAdaptive.tla`, not proved by the compiler. The
frameless entry (`task_mutex_acquire_frameless`) still spins; it is
confined to callers with no task (boot, init_once, evidence probes) by
`scripts/allowed_callers.tsv` (maintainer D40, #1586).

An authority-derived linear guard return checks the caller's consumption,
lexical lifetime and non-escape obligations. It does not prove that the guard
mint actually protects the phase/resource it names. The declaring API and its
real acquisition/release remain reviewed; extern terminal declarations remain
trusted. The relation adds no runtime pin, allocation or lock.

A scoped borrowed callback accepts only ordinary named Takibi bodies with
matching ownership modes and an explicit effect contract. It cannot be
retained or forwarded, and its entrance cannot escape as a function value.
The union of all named targets feeds existing rank, IRQ-restore and
record/witness analyses; it is not context polymorphism or a blanket exemption
for indirect calls. Existing inlining may give direct dispatch at an actual
callsite, while a generic body may remain in the image with pointer dispatch.
The native LockedCell fixture uses the actual BootPhase and real Mutex lock
word; its existing IRQ-mask provider is a single-threaded stand-in, not
hardware interrupt/scheduler evidence.

## Logical context lifetime boundaries

The compiler rejects `changes_witness_<View>` calls and inferred direct
wrappers while a local binding or argument temporary still contains that
indexed linear erased view kind. Owned arguments transfer the obligation;
borrows do not. A different generation or phase does not imply a different
logical context. Runtime function values cannot erase this call summary.
There is no generated runtime check or synchronization. Truthful mints,
complete context-change marking, extern/raw-call behavior and the remote
scheduling/reclamation protocol remain trusted. This is local lifetime
exclusion at declared boundaries, not inference of physical context writes.

## Explicit trusted boundaries

Every `unsafe` block is lexically scoped and must justify at least one operation
the checker identifies as unsafe; an unnecessary block is a compile error. The
block says that the author accepts the missing proof for that local operation.
It does not make neighboring operations correct and does not weaken ownership
rules globally.

- A field that authorities protect (`guarded_by(ProcessCurrent[self, phase],
  ProcessReserved[self, held])`, GitHub issues #2135, #2620). Trusted: each named
  authority's mint; the `-> &T @ i` of a function declared in the file of a
  struct, which says which record the reference reaches; and that no two values
  of the named types with one index stand for two writers at once. The borrow
  check keeps one writable view live per authority value, not per index. For a
  process record (kernel/CONCURRENCY.md) the last one rests on these: the
  state written in the record, which a start checks at run time before it
  makes a reservation and which no type ties to the reservations that exist;
  that one process does not run on two CPUs at once; that
  `scheduled_process_running_take` is given only a process that this CPU
  runs; and that the several `ProcessCurrent` values one CPU makes are used
  one at a time.
- Raw pointers and casts trust address validity, bounds, alignment, provenance,
  lifetime, and aliasing as applicable. A write and a read through a
  `*T` stand in an `unsafe` block (GitHub issues #2158, #2137); an access
  through a `*io T` carries no mark. The cast that makes one
  from a shared reference `&T` stands in `unsafe` too (GitHub issue #2158); a
  string literal is a `*u8` without a mark. A string-literal address, a kernel
  memory cast, and an MMIO cast have different rationales and are inventoried
  separately.
- The boot-phase mint (GitHub issue #1013). `boot_phase_mint`
  (`kernel/lib/boot_once.tkb`) is called once, at the top
  of each platform's `main` (and of the two QEMU test fixtures that attach
  the bootstrap console). Every `BootOnce` write borrows the token it
  returns, and `boot_phase_end` consumes it just before `CPU_ON`, so no
  write compiles after the end on that path. Trusted: that nothing mints a
  second phase, and that the secondaries see the boot writes because the
  boot core's stores precede the PSCI call that starts them.
- The scheduler online prefix (GitHub issue #1159). The private
  `kernel_online_cores` in `secondary.tkb` is an `AtomicWord`, loaded acquire
  and stored release. Its comparison and following store are not one atomic
  read-modify-write: CPU 0 remains the sole writer, in the serial boot
  report/attempt chain. `scripts/allowed_callers.tsv` and the existing
  compiled caller check close that chain on both platforms, including
  function-value references. `scripts/check_secondary_tick_count_layout.py`
  holds the private cell, exact clear/note/count bodies, closed caller rows
  and absence of extra aliases/writes in the declaring file. These are bounded
  build checks; the boot entry's CPU-0 selection, MMU-before-main ordering
  and one execution of main remain trusted. An acquire reading a release
  orders earlier boot-core writes; it proves neither target handshake nor
  CPU_ON hardware completion. Scheduling keeps the conservative contiguous
  prefix, separately from the world-stop possible-participant mask.
- The test-driver phase (GitHub issue #1462). `test_driver_phase_begin`
  (`kernel/kernel/test_driver_phase.tkb`) is called once,
  in `kernel_test_driver_run`, with `kernel_test_driver_phase_premise()`
  (`kernel/kernel/process.tkb`) as its argument, and stops unless that is
  true: CPU 0, the boot handoff not yet done, and the current record is the
  boot thread. The ext2 and rpi5 gem_tx fixtures borrow the token, and
  `kernel_process_boot_handoff` consumes it, so no fixture call compiles
  past the handoff. Trusted: that the premise, checked once at the begin,
  holds until the handoff. That holds because peers return Idle before the
  handoff, so the boot thread is resumed only on CPU 0, and a switch on
  CPU 0 reaches only processes the boot thread started, which do not touch
  the fixtures' private buffers. Also trusted: that nothing begins a second
  phase. The callers of begin, premise and end are rows of
  `scripts/allowed_callers.tsv`.
- `*io T` supplies volatile access semantics. The register address, width,
  permitted access direction, ordering requirements, and device state still
  come from the platform specification and driver reasoning.
- QEMU boot MMIO (`kernel/platform/qemu/device_map.tkb`). GIC and
  Virtio device windows come from the boot DTB; the bootstrap UART
  uses the platform's fixed address. Attachment checks the register
  extent before publishing handles. The physical base and extent must
  still refer to the intended device, including for the probing reads
  that identify a Virtio transport before attachment.
- xHCI register layout (GitHub issues #754, #804, #806). Each xHCI
  register block is its own io struct in `kernel/drivers/usb/xhci_regs.tkb`
  (capability, operational, runtime, doorbell array), with offsets relative
  to the block's base. Two things are trusted:
  - **The per-block offset tables.** `scripts/check_xhci_register_offsets.py`
    compares the io structs with its `SPEC` dictionary, which was copied by
    hand from the "eXtensible Host Controller Interface for Universal Serial
    Bus (xHCI)" specification, revision 1.2: sections 5.3 (Capability
    Registers), 5.4 (Operational Registers, port register sets at
    `0x400 + 0x10 * (n - 1)`), 5.5.2 (Interrupter Register Set, interrupter 0
    at runtime base + 0x20) and 5.6 (Doorbell Registers). The check passes
    only when the table and the structs agree; if either changes, re-check
    the table against the specification.
  - **The reader that places the blocks.** `rpi5_xhci_attach_bootstrap`
    (`kernel/platform/rpi5/device_map.tkb`) reads CAPLENGTH (low byte),
    RTSOFF (bits 31:5), DBOFF (bits 31:2), HCSPARAMS1 and HCCPARAMS1 from
    the controller, and `xhci_place_blocks` refuses a block that overlaps
    the capability block, is not 4-byte aligned, or ends past the device
    window (`RP1_USBHOST0_WINDOW_BYTES`, the size the boot DTB check
    requires). It then makes one window per block with
    `region_bytes_assume`. The controller's values themselves are discovered
    at boot, like a DTB reg entry, not trusted constants; the boot log
    prints them (`usb xhci: caplength=... rtsoff=... dboff=...
    max_ports=... context_bytes=...`). HCSPARAMS1.MaxPorts decides whether
    the driven port exists and HCCPARAMS1.CSZ sets the context stride.
- Register layout beyond xHCI (GitHub issue #805). Every other kernel io
  struct is compared by `scripts/check_register_offsets.py` with a table in
  that file, and each table entry names its source in `SOURCES`. The tables
  were copied by hand and are trusted, in three tiers:
  - **Public specification.** GICv2 (ARM IHI 0048B), PL011 (ARM DDI 0183),
    virtio-mmio (VIRTIO 1.x, 4.2.2), the BCM2835 system timer (BCM2835 ARM
    Peripherals, 12), the PCI Type 1 header and MSI-X table (PCI Local Bus
    3.0), RP1 MSIX_CFG (RP1 Peripherals RP-008370-DS, 6.1), and the RP1 GEM
    (Cadence GEM_GXL, whose user guide is not public). For the GEM the table
    follows Microchip's PolarFire SoC register header
    `mss_ethernet_registers.h` (polarfire-soc-bare-metal-library commit
    7c18b9ea, MIT), which agrees field for field with Linux `macb.h`. A web
    summary of the PolarFire register map gave UPPER_TX_Q_BASE_ADDR as
    0x4C4; the header's struct puts CBS_IDLESLOPE_Q_B at 0x4C4 and
    UPPER_TX_Q_BASE_ADDR at 0x4C8, and RPi5 TX works with descriptors whose
    upper address word is 0x10 (RP1's DMA offset), which it could not if
    TBQPH were elsewhere. So 0x4C8 stands.
  - **Raspberry Pi Linux source** (raspberrypi/linux commit bba53a11,
    rpi-6.6.y), the de facto specification for BCM2712 blocks with no
    public datasheet: `pcie-brcmstb.c` (PCIe misc and RC registers;
    HARD_DEBUG from `pcie_offsets_bcm2712`), `reset-brcmstb-rescal.c`,
    `reset-brcmstb.c`, `irq-bcm2712-mip.c`, and for RP1's Ethernet TX
    clock enable and the PHY-reset GPIO32 (#1163) `clk-rp1.c` and
    `pinctrl-rp1.c`, which the RP1 Peripherals datasheet's GPIO chapter
    agrees with. Only offsets and array sizes were taken.
  - **Board evidence or a stated stride.** PCIe UBUS_BAR2_CONFIG_REMAP_HI
    (0x40B8) is not named in Linux; it is BAR2 LO + 4 by the BAR1 LO/HI
    pair's stride, and the kernel writes it 0.
  The check passes only when tables and structs agree, and a new io struct
  fails it until a sourced table is added. The block base addresses and
  windows are outside it.
- Raw atomic intrinsics (`atomic_load_acquire`, `atomic_store_release`,
  `atomic_load_relaxed`, `atomic_store_relaxed`,
  `atomic_swap_acquire`, `atomic_fetch_add_relaxed`, and
  `atomic_compare_exchange_acquire`) make a cross-core ordering or atomicity
  claim. The inventory reports these blocks as `raw atomic operation`. The
  compiler counts each intrinsic call as a raw site under
  `--confine-raw-authority` (GitHub issue #989), so a call outside a file on
  `kernel/RAW_MINT_FILES` fails the kernel build; the mint list is the one
  place the files are reviewed. This identifies the review question; it
  does not prove the protocol correct. Bounded model check (GitHub issue
  #645): the kernel log's #612 publication (text word before length; record
  count before slot reuse; reader acquire loads and re-check) is checked by
  herd7 against the AArch64 model in `kernel/models/litmus/`, with unfixed
  controls, and `scripts/run_litmus_checks.py` ties each test's STLR/LDAR to
  the named functions in the RPi5 kernel object. The two-thread shapes are
  what is checked; other orderings in log.tkb remain reviewed.
- The order of a release store and a later acquire load (GitHub issue #2894)
  rests on the instructions chosen: STLR and LDAR on AArch64, XCHG and MOV on
  x86-64. The x86-64 pair is checked under herd7's x86-TSO model
  (`kernel/models/litmus/StoreLoadAmd64.litmus`), and a compiler test reads the
  XCHG in the object code of each kind of release store. Nothing finds code
  that needs the order on riscv32, whose lowering does not give it, or code in
  assembly files that needs it from a plain store.
- DMA/cache builtins provide target-specific cache and ordering operations.
  Buffer ownership, descriptor validity, device completion, cache topology,
  and the chosen protocol remain trusted unless represented by separate
  checked types and state transitions.
  Relation to the DMA ownership model (GitHub issue #994 step 1,
  2026-10-25): three groups, by what a call can break; only (a) is confined.
  (a) Raw-pointer cache maintenance, `dma_prepare_tx` (clean) and
  `dma_prepare_rx`/`dma_finish_rx` (invalidate): direct calls only in
  `exception_evidence.tkb` (crash-snapshot writeback, no DMA transition),
  which is mint-listed. Protocol and
  dma_fixed cache work reaches the same
  lowerings only through generated wrappers (`__protocol_dma_*`) on their
  checked publish/finish edges. Under `--confine-raw-authority` each direct
  call is a counted raw site, an error outside `kernel/RAW_MINT_FILES`. (b) Zero-argument ordering (`dma_publish`,
  `dma_consume`, `signal_fence`, `dsb_ish`, `dsb_ishst`,
  `isb`): called in virtio_blk, virtio_blk_dma, virtio_net (submit and
  used-ring observation), uart_rx_ring, mmu, gicv2, timer, tcp, ext2
  mutation_lock and log_ring_trace; a call names no address and cannot
  break a type's claim, only its omission can, so a mint list would confine
  the harmless direction and would re-list virtio_blk_dma.tkb, which #740
  took off. (c) Ownership transitions (`dma_begin_*`,
  `dma_finish_owned_*`): the #740 capability split itself; the finishing
  calls are already confined per function by
  `scripts/allowed_callers.tsv`, so counting them would duplicate that
  list.
- Translation system intrinsics (GitHub issue #1028). `tlbi_vae1is` and
  `tlbi_aside1is` (an operand selecting a VA or ASID) and `msr_ttbr0_el1`,
  `msr_tcr_el1`, `msr_mair_el1` and `msr_sctlr_el1` (the table base and the
  translation, attribute and MMU control words) take an unchecked `usize`
  that decides which memory every later access reaches, so each direct
  call is a counted raw site under `--confine-raw-authority`, an error
  outside `kernel/RAW_MINT_FILES`. All six are called only in
  `kernel/arch/arm64/mm/mmu.tkb` (already a K mint file). Zero-argument
  TLBI (`tlbi_vmalle1`, `tlbi_vmalle1is`), the DAIF immediates and the
  timer writes (`msr_cntp_*`) name no address and are not counted; what an
  operand is set to (page-table contents, the TLBI-after-unmap order)
  stays reviewed in mmu.tkb. The RISC-V `csrw_satp` (GitHub issue #1548,
  the table base and mode) and the `sfence_vma_asid` / `sfence_vma_va`
  operand forms (#1841 slice 5c) are counted the same way; only
  kernel/arch/riscv files call them, and no aarch64 kernel compiles those.
- Fixed DMA records (`struct dma_fixed`) carry buffer ownership in CPU and
  Device tokens, so the checker rejects CPU access while the device may
  use the buffer. What stays trusted is the observation that returns
  ownership: `dma_finish_owned_rx`/`_tx` compile only in the record's
  declaring file, the compiler's `--dma-fixed-module dma` fixes which files may
  declare a record (the members listed by `kernel/drivers/dma_fixed.tkb`,
  #1008), and `scripts/allowed_callers.tsv` fixes which functions
  there may call them and which device observation each trusts (descriptor
  ownership bits, a used-ring advance, a reset read back, GEM's halt report).
  The compiler-created owner slot starts with the one CPU token.
- Retained Ethernet RX initialization carries the clipped extent with the
  exact RX completion owner. The verifier checks the sealed constructor,
  its generated completion and readonly byte accessor, and the span copied
  under the live loan. The resolved caller policy confines the constructor
  to the receiver on each target. Trust stays with that receiver's reported
  device length and its association with the matching descriptor, the
  completion observation, and the existing generated cache work.
- Device protocols (a `protocol` whose region is `tx` or `rx`, SPEC.md
  "Device protocols") put the cache work in generated wrappers on the
  publishing and finishing edges, and give an address only as a span of a
  device-state owner, or of a writable state declared `addressed`.
  Checked: no other CPU-access state yields a span and no device state
  reaches the region; a span dies with its owner; the region's
  extent is whole cache lines; every region reaching P_init starts on a
  line -- its concrete backing global is line-aligned and its element
  offset is whole lines, followed through direct calls (#779,
  lib/line_owner.ml), with anything not fixed at compile time refused. Trusted: the generator's placement of the
  cache operations (Protocol_decl.source_of) and the reuse of the
  `dma_prepare_tx`/`_rx`/`dma_finish_rx` lowerings; that the declared
  direction is what the device does (a device that writes a `tx` region is
  outside the proof); for an `addressed` state, that the device does not
  read the region while the CPU holds it -- for xHCI, that the controller
  fetches TRBs only after a doorbell and that a doorbell is rung only from
  a publishing lowering, after the generated clean; the `observe` lowerings of the files in
  `kernel/DEVICE_SEMANTICS_FILES`, which assert completion and quiescence
  like a dma_fixed mint file; for a `device access write` state (GitHub issue
  #2550), whose memory the device reads while the CPU writes it, what the
  compiler cannot see and the declaring file states: that no more entries are
  pushed than the device has consumed plus the ring's length, that an element
  which is stored again is not in use, that `last` names the field the device
  reads first, and that a structure with an index is declared as a ring and
  not as a table. The order is not trusted: a plain write there does not
  compile, no operation moves the index before its entries are clean, and
  the linked images are checked for it (`check_live_write_order`);
  `unsafe dma_span_address` and the bus
  translation applied at its bus's one site, `kernel/drivers/dma_address.tkb`
  or, for RP1, `kernel/drivers/rp1_dma_address.tkb`. Also trusted: that a stored
  owner is the one the device was programmed with. An owner kept in a
  `Place(exists b: addr. ...)` slot has an existential region identity,
  because the slot's type closes it, so a driver that stores ring
  B's owner where the controller was given ring A's address type-checks
  (a driver error, not a memory-safety one: each owner still holds exactly
  its own region). Holder-tied identities (GitHub issue #750) would let the
  slot name its region and reject that statically. The emitted TLA+ model of
  a device protocol checks the order of the generated cache steps against a
  cache abstraction (GitHub issue #778; bounded, `make modelcheck`); the
  steps come from the same `Protocol_decl.cache_step` as the wrappers, so
  what stays trusted is that abstraction and the lowering of each builtin,
  not the placement. A snapshot observation's per-element invalidate is
  modeled too (GitHub issue #801), as one step with the copy. The emitted
  model has one cache; that a builtin's maintenance reaches every core's
  lines (shareability, migration) is checked once, independent of the
  declaration, by `kernel/models/DmaCacheVisibility.tla`, and stays
  trusted in each builtin's lowering.
  The line size that model and the `dma_fixed` alignment assume (CTR_EL0
  DminLine and CWG at most `DMA_CACHE_LINE`) is checked, not trusted: every
  core reads its CTR_EL0 at bring-up and halts otherwise
  (`kernel_cache_geometry_require`, GitHub issue #759).
  The maintained consumer is the xHCI producer rings
  (`kernel/platform/rpi5/usb_xhci_rings.tkb`): its trusted observations are
  a nonzero completion code from `usb_await_event` for the one outstanding
  request, taken only from an event whose TRB Pointer lies in the
  request's TRBs and, for a transfer, whose slot and endpoint are the
  request's (`kernel/drivers/usb/xhci_event_match.tkb`; trusted: the TRB
  address identifies the request because the driver is synchronous and an
  unobserved ring stays InFlight until reset), and `xhci_halt_and_reset`'s confirmed
  halt and HCRST (`xhci_rings_quiesced`). The four rings share one protocol
  and live in four slots chosen by index, so a ring owner parked in another
  ring's slot is the wrong-ring case above. The same file holds the
  scratchpad buffers and array and the ERST, published for a session and
  returned only on that confirmed reset, and the input context, returned
  when the first Command Completion Event after its publication arrives:
  trusted, that this event belongs to the command that read it, which holds
  because each caller publishes the input context immediately before issuing
  that one command. The event ring and the output device context, which the controller
  rewrites for the whole session, are rx owners read through snapshot
  observations: trusted, the event TRB's Cycle bit as the mark of a whole
  entry, and that the output context's slot and EP0 words are written when
  Address Device completes. The DCBAA (`usb_xhci_bus.tkb`) is a `device
  access write` table: emptied and published for a session, written one
  whole entry at a time while the controller runs, and returned only on the
  confirmed reset that the rings' observation reads. Trusted: that the
  controller reads a slot's entry only for a slot that is enabled, so the
  entry which `xhci_dcbaa_publish` stores is not in use. The compiled
  caller policy confines `xhci_dcbaa_start` to setup and
  `xhci_dcbaa_store` to matched slot publication. For the configured single
  slot, a successful matching Enable Slot completion with an ID in 1..64
  permits a private linear update view indexed by slot and guarded command
  generation. The checked table store, whose clean the compiler emits,
  produces the publication view consumed by Address Device submission. The
  same device guard serializes the sequence. Event truth remains an audited
  premise. The output context remains
  live through confirmed controller reset, including if Address Device
  is abandoned or fails. Concurrent commands
  and sub-region authority remain separate from these transient views.
  Every device-visible address of a span is minted in two files,
  `kernel/drivers/dma_address.tkb` (2026-10-29, #1162) and, for the devices
  behind RP1, `kernel/drivers/rp1_dma_address.tkb` (#2764: a kernel without
  RP1 links the first alone), under one rule: a
  span's CPU physical address is `dma_span_address`, and a device sees it
  plus the inbound offset of its bus -- 0 for QEMU virt's virtio-mmio
  (`virtio_span_address`), the boot-DTB-validated `rp1_dma_pci_offset` for
  RP1's GEM and xHCI (`rp1_span_bus_address`, the one unsafe call of a
  `call` file of `kernel/RAW_MINT_FILES`); the CPU-side DDB look takes
  the physical address (`dma_span_cpu_address`). Each function's callers
  are fixed in `scripts/allowed_callers.tsv`. That a driver uses its own
  bus's function is the compiler's since #2494 and #1171: the functions
  answer a type of the bus, whose field is private to its file, and the
  registers, descriptors, TRBs and pointer tables take that type, so a
  number, another bus's address, or the low half where the high one belongs
  does not compile (`dma-address` in `test/test_takibi.ml` holds the list of
  fields). Trusted there: that a field that takes an address is declared with
  one of the types, which the compiler cannot know (no function takes a
  number since #2550: the virtio descriptor tables, the avail rings and the
  DCBAA have a span of their `device access write` state);
  word 0 of a GEM descriptor, a plain `u32` because the ring's snapshot tests
  its ownership bit, so a driver can still assign it a number; and that a
  TRB made by `xhci_trb_plain` is of a type without an address. Also
  trusted: that a device touches only the span's bytes; on RP1 the PCIe inbound window bounds the second to one 256 KiB arena in
  hardware (#1032, `pcie2_dma_inbound_setup`), and the board's DTB gives GEM
  and xHCI no IOMMU; within the arena, and on QEMU, it stays trusted. The
  gem-tx lane's `window-closed` mode is board evidence of it, for GEM and xHCI:
  the other inbound BARs read back disabled, and neither device crosses it in
  either direction (#1254, #1268). For xHCI the read direction is a transfer
  that completes nothing through a moved window, where the undelivered event
  and the unfetched TRB look alike. Those BAR offsets come from Linux's driver and stay trusted.
  `kernel/drivers/block/memory.tkb` left the list too (2026-10-26, #637):
  its USB run read slices `block_run_data` with a compiler-proved bound.
  `kernel/drivers/net/virtio_net.tkb` keeps one raw site (2026-10-28, #637):
  its descriptor tables and avail rings are the owners described below, and
  its span export is the mint's `virtio_span_address`. The used rings' CPU addresses for that look come
  from `dma_span_cpu_address`, not from the address given to the device
  (#2494). DDB's lock-free acquire load of the RX used index
  requires the same stopped-machine witness as the GEM look below (#1164).
  `kernel/drivers/block/virtio_blk.tkb` left the list (2026-10-29): its
  descriptor table and avail ring are owners written through checked
  indexes (#1161, #2550), and its span export moved to the mint (#1162).
  A snapshot observation (decision E1) trusts its lowering's validity test:
  that an element whose ownership marker says "written" (for an xHCI event
  ring, a Cycle bit equal to the consumer cycle state) was completely
  written by the device before the marker. That the marker is read before the
  rest is not trusted: the observation names it (`snapshot first f`) and the
  compiler emits the order (GitHub issue #2493). Trusted instead: that `f` is
  the field the device writes last, and that no order is needed where the
  observation says `unordered` (xhci_out_read, one word); and that the release
  lowering
  tells the device only about entries the consumer has copied.
  The virtio-net packet buffers (`kernel/drivers/net/virtio_net_tx_dma.tkb`)
  are the #740 pool, `txrx` owners: trusted, that a used RX entry naming a
  descriptor means the device has written that descriptor's buffer, and
  that a TX used-index advance past the driver's shadow means it has read
  the one buffer posted, both read from a snapshot of the used ring. The
  virtio used rings (`kernel/drivers/virtio_used.tkb`, block and net, on
  the modern transport) are rx owners on backing globals of their own and
  are read only through snapshots: trusted, that a confirmed reset (status
  read back zero) ends the device's writes to a used ring. The block reset
  path's final status read now constructs a private linear
  VirtioUsedResetConfirmation[&block_device_lock], consumed by the quiescence
  action, and a linear VirtioBlockReset, consumed by the same action of the
  queue's other memory. The compiler excludes fabrication outside its file and reuse;
  hardware reset semantics remain trusted. The mint selects only
  VIRTIO_USED_BLK, and its sole compiled caller is virtio_blk_reset, which
  requests and polls reset while holding BlockDeviceGuard. The allowed
  caller table checks that repository boundary, not general device/region
  identity or the temporal meaning of a status read. The descriptor tables
  and avail rings (`kernel/drivers/virtio_queue.tkb`, block and net, #2550)
  are `device access write` owners. Trusted: that a driver describes a
  descriptor and offers a head only while the device does not hold them (block
  has one request in flight; net posts a descriptor again only after its used
  entry), which also bounds the pushes by the ring's length; and that the
  driver notifies the device with the number of the bell that
  `virtio_queue_submit` returns, which is linear, so it cannot be dropped, and
  exists only after the index is visible. A transmit the bounded wait cannot confirm parks its buffer
  in a terminal device state, so no later write to it type-checks.
  The RP1 GEM descriptor rings (`kernel/drivers/net/rp1_gem_desc.tkb`) are
  rx owners, since GEM writes back into the descriptors it owns: trusted,
  that the RX ownership bit or the TX USED bit seen in a snapshot taken
  after invalidating the descriptor's line ends GEM's access to that ring
  (one RX descriptor, one TX frame in flight), that a confirmed halt ends
  TX descriptor reads, and, for both `addressed` Ready states, that GEM
  fetches a TX descriptor only after TSTART and never writes an RX
  descriptor whose ownership bit is set. GEM's packet buffers are the #740
  pool in the same file, `txrx` owners: trusted, that the ring observation
  above ends GEM's access to the one buffer its descriptor held, and that
  a buffer's address reaches a descriptor only from its device state's
  span.
  Generated protocol files (`<protocol Name>`) are exempt from
  `--confine-raw-authority`, as the built-in region file is
  (`lib/raw_authority_policy.ml`). The reason: a `u8` element read or write
  through `region_at` is a derived `*u8` dereference, so the generated
  `P_S_read`/`P_S_write` of a `u8` protocol count as raw sites, and no
  source file can be named as their mint file. What this trusts: that the
  generator (`Protocol_decl.source_of`) emits raw reads and writes only
  through `region_at` on the owner's own retained region, with the index
  proved against the count. It is the same trust as the built-in region
  definitions. The raw-dereference ratchet still counts these sites per
  generated file (`scripts/raw_deref_budget.tsv`, `<protocol ...>` rows),
  so a generator change that adds raw sites fails the build until it is
  reviewed.
- Per-CPU storage (`struct per_cpu`, indexed only by the `cpu_authority`
  value) is checked by the compiler. Trusted: `kernel/kernel/cpu_authority.tkb`
  reports the CPU it runs on (`cpu_id()`). Normal `preempt_off` regions hold
  the stack-local preempt count, exclude `may_block`, and keep their authority
  inside the block. The IRQ-return consult reads the interrupted stack's
  count before admitting an EL1 switch. TPIDR_EL1 is a layout assertion at
  normal entry, not the storage location of that count.
  The approved `exception_cpu_here` constructor is different: it changes no
  count, checks no TPIDR, and creates unscoped authority. Its physical
  non-migration premise is the reviewed masked exception, complete-stop or
  fail-stop context, not a consequence of a successful compile. The private
  index must be constructed in the authority's definition module; all uses
  are confined to exact exception_evidence callers. The compiled caller and
  function-value checks in the compiler caller policy (the rows are
  `direct`, #1008) and the compiler's rule that every CpuHere mint in the
  authority file is `private` or `private(M)` (here `private(arch)`)
  enforce that boundary. They do not grant general ordinary-code mint
  permission.
  The PMU sample mint is separate. Its only caller passes the one MPIDR
  observation after online and bounds checks. The compiled caller rules
  also confine that handler to the platform PMU IRQ clear functions.
  Per-CPU sample writes require this authority; reset and report borrow
  complete stop. The ordinary IRQ cannot migrate before its same-frame
  return, and a nested debugger stop resumes that same interrupt. This
  IRQ premise and the actual MPIDR argument remain reviewed source
  obligations. The mint changes no preempt count and reads no TPIDR.
  The IRQ-off sample mint relies on the already masked hook context.
  The build checks the reviewed mask and hook body order and restricts
  calls to the named open and close hooks. All three manual constructors
  require direct calls. The checker refuses function-value references even
  inside an approved caller.
- Exception retained CPU stores use that same approved manual authority.
  Complete-stop DDB readers use scalar `stopped_read` plus sequence freshness;
  sequence freshness alone grants no complete-stop authority. Crash reporters
  retain their own capture, observed copy, and preallocated staging. The flat
  debugger-visible mirror uses the compiler publication protocol. Readers
  check `publish_copy` success before consuming output. A failed recheck
  leaves the observed destination unchanged.
  A single atomic claim protects both reader records from same-CPU reentry;
  different CPUs claim different cells. The records are inside the claimed
  cell, so the compiler refuses an access without the claim, or with another
  cell's. Trusted is the mint in `kernel/lib/claim_cell.tkb`: that a claim
  exists only after the swap found the word free. The terminal exception
  context supplies physical CPU stability.
  `scripts/check_exception_cpu_snapshots.py` closes the exact publisher,
  reader adapters and terminal no-rearm flag.
  The mirror's class `publish` is the compiler's, and
  `scripts/buildcheck_global_protection.py` accepts it: the global is private and
  only the publication built-ins and a cache clean reach it. That one writer
  uses a slot at a time is not part of the class and is reviewed. The source
  policy is a bounded trust boundary, not a proof of arbitrary control flow
  and manual-mint lifetime.
- ASID hardware configuration uses two private `no_copy` words in
  `kernel/mm/asid_boot_config.tkb`, preserving their 8/255 initial
  payloads and debugger-visible symbols. Each write consumes a private
  linear writer minted, `unsafe`, for that word's address. Existing privacy/no-copy/view/linear checks protect consumers;
  `scripts/check_asid_boot_config.py` binds the exact small library, its
  two mints and the primary initialization order. `scripts/allowed_callers.tsv`
  confines the mint to `asid_boot_config_initialize`, that to `asid_init` and
  it to `kernel_mmu_init`. Layout facts and
  `scripts/buildcheck_asid_boot_config.py` bind actual normal/debug linked
  symbols, one-word offset-zero payloads and defaults; its separate-file API
  controls exercise the real private types.
  The class `boot_default` is the compiler's. The library internals,
  uniqueness of the unsafe mint, assembly boot order before CPU_ON and
  stopped debugger stores remain trusted. A read before the write is not
  detected and gives the initial value. Reads remain plain loads without readiness
  checks; dynamic ASID allocation/generation/rollover retain their existing
  separate LockedCell protocol.
- Root 0's record, `address_space_backing_root0`, is the one production global
  that no type protects. It is alone in `kernel/mm/boot_root_storage.tkb`, and
  each use is inside `unsafe`, which asserts one writer on the boot core before
  CPU_ON and no write after that. `scripts/allowed_callers.tsv` confines the
  writer to the boot-root constructor, `scripts/check_asid_boot_config.py` fixes
  the text of the file, with the order around MMU activation, and
  `scripts/buildcheck_global_protection.py` fixes its uses, layout, callers and
  publication assembly. A read before the write is not detected.
- WorldStop's private generation uses the existing AtomicWord, like its
  other fields. The recursive composite classification checks field types;
  it does not prove the stop protocol. The existing claim gate still
  serializes the generation load/increment/store, exhaustion refuses rather
  than wraps, and only current-generation acknowledgements permit a complete
  token. Private callers, raw mints, ARM ordering, firmware and physical
  holding remain the reviewed protocol boundary. MachineStopped and
  WorldStopped retain their different authority. Existing bounded WorldStop
  and WorldStopRetry models are evidence under their stated bounds and
  assumptions, not a whole-protocol proof from atomic access alone.
- NetworkCapabilityStore's installed_once is an AtomicWord beside its
  existing Mutex and Place. BSS zero, the sole private writer storing one
  under that mutex, no clear and no field pointer escape establish the
  current boolean domain; AtomicWord itself does not prove zero/one. The
  nonzero reader remains under the same lock. The recursive composite
  classification checks field types, not the Mutex/Place waiting protocol.
  Existing guard, device identity, try-lock/DDB and caller/mint premises
  remain; no new authority or atomic-bool capability is introduced.
- ExecutionState's stopped diagnostic copy contains scalar slot/generation
  words and live bits, not handles or mutable loans. Each peer captures its
  own typed store before the holding pen acknowledges the stop; the debugger
  captures its own CPU with the world stopped. Complete-stop readers use
  `stopped_read` and revalidate the pool generation before the existing
  stopped record inspection. Retiring the capture and restricting its two
  entry/exit callers are part of the reviewed stop protocol. The always-on
  run-guarded PID/live trace publication is separate; its coupling to the
  four placement setters is checked by
  `scripts/check_execution_state_publication.py`, a source-shape boundary,
  not a proof of arbitrary control flow or whole-call-graph stack use.
- DDB's lock-free GEM RX look (`kernel_net_rx_frame_pending` in
  `kernel/drivers/net/rp1_gem.tkb`) answers no only after cleaning and
  invalidating the descriptor line to the point of coherency (#1095).
  Trusted: the three-instruction assembly helper
  `kernel_ddb_dcache_clean_invalidate` in `user_entry.S` (`dc civac`,
  `dsb ish`, `ret`; the compiler has no builtin for it), and that
  clean+invalidate is safe whichever side owns the line. Its one caller is
  fixed by the compiler caller policy; the `debug_stopped`
  effect check still keeps the look lock-free. Both drivers'
  `kernel_net_rx_frame_pending` functions borrow
  `MachineStopped[&kernel_world_stop]`, so the caller must hold the stop
  witness (#1164). Both raw reads remain trusted: the witness establishes
  the stop, while the ring address and its lifetime rely on the driver
  and device contracts.
- ext2's operation scratch is a pool of `KERNEL_MAX_CORES` slots, each
  reached only through a linear `Ext2Slot` (#638). The compiler checks that
  an operation releases its slot on every path, never twice, and never uses
  it after the release. Trusted: `ext2_slot_acquire` in
  `kernel/fs/ext2/ext2.tkb` returns a slot no other live token names, which
  its compare-exchange over the slot words provides. That one operation
  holds one slot at a time, so the pool cannot deadlock, is a build check
  (`scripts/check_slot_pool_entries.py`), not a type rule.
- The block layer's per-operation state (the read-ahead run, the block
  cache's entries and write counts, the block counters) is the same shape:
  a pool of `KERNEL_MAX_CORES` slots reached through a linear `BlockSlot`
  (#638). Trusted: `block_slot_acquire_from` in
  `kernel/drivers/block/block_slot.tkb` returns a slot no other live token
  names (its compare-exchange; the `cpu_id()` memory.tkb's
  `block_slot_acquire` hands it to try first is a locality hint, not
  trusted). `kernel/drivers/block/block_cache.tkb` takes the `BlockSlot`
  itself, and its entry arrays are `owned_by(BlockSlot.index, ...)`
  (#1159), so the compiler confines a holder to its own set.
  `scripts/check_slot_pool_entries.py` checks the one-slot-per-operation
  rule for both pools.
- The ext2 exec staging (the PT_LOAD source file, a dynamic pair's
  interpreter file, the one-block read buffer) is the same shape: a pool of
  `KERNEL_MAX_CORES` slots reached through a linear `ProcessImageSlot`
  (#638). Trusted: `process_image_slot_acquire` in
  `kernel/mm/process_image.tkb` returns a slot no other live token names
  (its compare-exchange). The one-slot-per-operation rule is the same build
  check.
- An execve's ELF metadata windows (the argv[0] image, a dynamic pair's
  primary and interpreter) are the same shape: a pool of `KERNEL_MAX_CORES`
  slots reached through a linear `ExecWindowSlot` (#981). Trusted:
  `exec_window_slot_acquire` in `kernel/init/exec.tkb` returns a slot
  no other live token names (its compare-exchange). A resolved plan's image
  slice points into the slot's bytes and is not checked to die with the
  slot: kernel_process_child_exec_prepare maps it before the release. The
  one-slot-per-operation rule is the same build check.
- The syscall scratch (`SyscallScratch`: file, path, sockaddr, uname,
  rlimit, interpreter and ELF buffers) is a pool of `KERNEL_MAX_CORES`
  slots reached through a linear `SyscallSlot` (#638), acquired narrowly
  around each handler that uses it. `scratch` checks per-call initialization,
  and `owned_by` ties each slot access and derived view to the live token.
  Trusted: `syscall_slot_acquire` in
  `kernel/kernel/syscall.tkb` returns a slot no other live token names (its
  compare-exchange). `scripts/check_slot_pool_entries.py`, a build check
  rather than a type rule, keeps one slot per operation, keeps every slot
  holder of every pool from reaching a scheduler sleep
  (`kernel_process_block_*`), and keeps a slot from being returned out of
  the function that acquired it. The source graph conservatively follows
  known function references as well as direct calls. Function values that
  transitively reach an acquire, the ext2 mutation lock or a scheduler
  sleep are refused, including local nonholder aliases: the check does not
  prove nonescape. This is a source/build policy, not arbitrary indirect
  call soundness; integer-to-function casts and unknown external callback
  targets are not resolved by it. The rank and existing scheduler-sleep checks
  cover foreign borrowers, and slot return signatures are checked across
  production kernel files, with only the named issuers exempt. The check
  groups the BlockSlot wrapper with its existing backing issuer. For
  local acquisitions it recognizes only direct let bindings through a
  same-block standalone canonical release of that token, with no intervening
  shadow or reassignment. Other consumption remains a conservative held
  tail; borrowed holders keep the whole-body rule. The source recognizer
  and the named acquire/release boundary correspondence are build-check
  trust, not a compiler ownership or arbitrary control-flow proof.
- Body-checked `borrows` contracts and owner provenance carry the lifetime
  of slot-owned exec metadata through ELF plans, aggregate copies, variant
  payloads, direct references, projections and reborrows. The compiler checks
  retention/return summaries and rejects unknown external or indirect
  transfer. Whole-value union is conservative; there is no new runtime loan
  representation. Ordinary reference/slice and non-resource pointer helpers
  may receive inferred non-retention and result-dependency proposals, checked
  by the same body rules before acceptance. The finite monotone worklist is
  independent of Z3. Unknown calls and legacy return relations remain
  conservative boundaries; this adds no proof of general heap separation or
  of the inference/checker implementation itself. Fresh local addresses and their aliases retain storage
  dependencies at checked boundaries; explicit data borrows cannot return or
  retain field addresses. The closed AtomicWord cell registry describes
  synchronous address use, while atomic scalar operands reject retained
  borrowed-address provenance. Ordering and physical lock/guard pairing are
  still separate reviewed premises. The existing slot mint's unique index and correspondence
  to its physical storage remain trusted, as do ordinary raw pointer validity
  and the separate reviewed `@` driver return contracts. Boot mapping uses
  the existing exec window pool and releases its slot after the last plan use.
- Definite initialization (SPEC.md, "Definite Initialization") still trusts
  raw initialization assertions and compiler extraction. Scratch array facts
  now name the selected slot/owner binding. Different selectors do not share
  facts, and owner consumption, selector writes and rebinding invalidate
  dependent facts. This does not prove an issuer returns unique fresh storage
  or establish arbitrary alias equivalence. Each
  `unsafe { assume_init(...) }` states that bytes were written by means the
  checker cannot see. Maintained `assume_init` sites are listed here,
  each named `path:function` (`scripts/check_assume_init_sites.py` refuses
  an unlisted site and a stale entry, GitHub issue #764).
  `kernel/mm/user_memory.tkb:copy_from_user` trusts the assembly leaf
  `user_copy` to have stored every byte of the destination when it answers 0
  (#2372); any other answer makes the call return false, which promises
  nothing about the destination. The native pool site is
  `linux_user/intrusive_pool/intrusive_pool_lib.tkb:intrusive_pool_init_retaining`:
  the preceding raw zero_fill writes exactly sizeof(Mutex) bytes at the
  inline lock's address. The caller supplies unpublished storage with no
  live guard or usable alias. The assertion covers that lock only, after
  the write; all remaining pool fields are checked stores. This makes the
  existing raw initialization premise explicit, not a new freshness proof.
  The four former sites now carry a `requires init(...)` checked at every
  call: `syscall_path_view_here` since GitHub issue #954, and execve's
  `file_buffer` staging helpers (`syscall_exec_argv_here`,
  `syscall_exec_path_here`, `syscall_script_line_here`) and every function
  between them and `syscall_execve_current`'s zero fill since GitHub issue
  #974. Scratch-slot contracts now distinguish selector bindings/field paths
  and constant indices. Selector writes, owner consumption and rebinding
  invalidate dependent facts. Local arrays are tracked as initialized
  intervals. These are compiler transfer rules, not solver-derived ownership
  or freshness proofs; alias equivalence and external writers remain separate
  proof boundaries. Ordinary mutable-reference calls require
  initialized fields; their former implicit field-fill premise is gone.
  Whole-record and record-array `init` contracts check padding as well as fields;
  `init_fields` transfers only fields. Mutable aggregate calls discard
  pre-call padding facts; whole-byte output contracts can restore them.
  A struct value brings no padding, a variant's unused bytes are padding, and
  a byte view of storage that is no tracked place (behind a reference or a raw
  pointer, a slice element, an ordinary global) needs a type without padding.
  A direct cast from a pointer, reference or slice that leads to a padded
  struct, directly or through arrays, to a pointer to another element is
  refused (#2564). A pointer made from an integer is not checked: the cast
  needs `unsafe` unless the integer is a literal, each read through it needs
  `unsafe`, and that `unsafe` asserts that the bytes read were written.
  Z3 re-checks finite leaf coverage at tracked reads, whole-record contracts
  and output returns, plus the existing interval goals. Its premises are
  the flow checker's state facts and layout leaves, not an independently
  derived source execution: extraction, alias tracking, transfer rules and
  assumptions about untracked values still need compiler trust.
  Body-derived stored-address and owner frames also remain compiler transfer
  rules. They recognize checked growth, activation and insertion paths into
  named static backing arrays, preserving fresh inline-local metadata only
  across proven payload stores or writes to unrelated named globals. Unknown
  writes, reset and unsupported aliases discard the derived facts. Static
  object placement remains a backend premise; these rules do not prove page
  uniqueness, general heap lifetime, concurrency or assembly instructions.
- Audited assembly output wrappers in `user_entry_extern.tkb` export only
  the output address and assert initialization after the assembly returns.
  `kernel/arch/arm64/kernel/user_entry_extern.tkb:el1_resume_probe_checked`
  trusts the landing's five register-pair stores
  (ten usize words);
  `kernel/arch/riscv/kernel/user_entry_extern.tkb:el1_resume_probe_checked`
  trusts its riscv32 landing's six word stores, at offsets 0 to 20 (no image
  links it yet);
  `kernel/arch/arm64/kernel/user_entry_extern.tkb:crash_snapshot_copy_leveled_frame`
  trusts four usize
  stores in `crash_snapshot_copy_saved_frame`. The linked ELF check verifies
  eight-byte stores at offsets 0, 8, 16 and 24 from the incoming output
  pointer and a straight-line return. The source frame offsets and the
  wrapper's pointer lifetime remain audited premises. The resume probe
  retains a private pointer during the invocation: no use after return, before a new
  invocation overwrites it, is an audited premise. Neither the instructions
  nor that lifetime premise are proved by Z3. Callers receive only the
  specified initialized prefix; no runtime clearing or init flag is added.
- Standalone EL0 syscall output contracts are audited cross-image premises.
  They do not prove correspondence with the separately compiled kernel.
  `kernel/arch/arm64/kernel/el0_getcpu.tkb:el0_getcpu_output` trusts successful
  getcpu with a non-null CPU destination to write its four-byte prefix.
  `kernel/arch/arm64/kernel/el0_read.tkb:el0_read` trusts a successful read to
  write exactly the returned prefix; error and oversized returns grant none.
  `kernel/arch/arm64/kernel/el0_clock.tkb:el0_clock_gettime` trusts successful
  clock_gettime to write both u64 words of its timespec.
  `kernel/arch/arm64/kernel/el0_affinity.tkb:el0_getaffinity` trusts the
  eight-byte sched_getaffinity result to follow the complete mask copy.
  `kernel/arch/arm64/kernel/el0_termios.tkb:el0_tcgets` trusts successful
  TCGETS to follow all 36 termios-byte writes. These wrappers export borrowed
  output addresses only for the synchronous syscall and assert initialization
  only after the checked success result. They add no raw dereferences or
  blanket clearing. Their callers retain checked reads and prefix contracts.
- Additional ABI fixture assertions are deliberately syscall-specific.
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_getcpu_pair` trusts
  successful getcpu to write one u32 to each of its two output slices.
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_getrlimit` trusts
  successful prlimit64 to copy the sixteen-byte old limit.
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_pipe` trusts successful
  pipe2 to write both u32 descriptors (eight bytes).
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_clock_output` trusts
  successful clock_gettime to write sixteen bytes; failure grants none.
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_stat` trusts successful
  newfstatat to follow the kernel's 128-byte clearing and field writes.
  `kernel/arch/arm64/kernel/user_payload.tkb:rusage_total` trusts successful
  getrusage to follow the kernel's 144-byte clearing and timeval writes.
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_altstack_output` trusts
  successful sigaltstack to write ss_sp and ss_size at byte ranges [0,8)
  and [16,24). It grants no padding guarantee for bytes [12,16).
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_readv_probe` asserts
  only eight output bytes after each of its two readv calls returns eight;
  the second call must stop before its invalid next segment. Descriptor
  construction and retention are separate obligations, not discharged by
  this output assertion. Normal descriptors use compiler-owned borrowed
  spans. The negative call uses `user_payload_readv_fixture.S`: an audited
  leaf that builds two stack descriptors, invokes readv synchronously, and
  retains no address. It is linked only with user_payload test images, not
  the kernel or ordinary programs. Its instructions are not proved by Z3.
  `kernel/arch/arm64/kernel/user_payload.tkb:payload_scheduler_probe`
  trusts scheduler_probe_run's unconditional initial strb to write exactly
  one byte before any return. Its address is borrowed for the invocation.
  `kernel/arch/arm64/kernel/terminal_probe.tkb:terminal_probe_size` trusts
  successful TIOCGWINSZ to clear all eight bytes before setting dimensions.
  `kernel/arch/arm64/kernel/terminal_probe.tkb:terminal_probe_reap` trusts
  wait4 without WNOHANG to write four status bytes before returning the
  requested positive pid, in both immediate and resumed delivery paths.
  `kernel/arch/arm64/kernel/signal_boundary_probe.tkb:interrupt_svc_output`
  trusts the existing assembly's unconditional `str x21, [x5]` after svc
  and before its sole normal return to initialize one handler-count word.
  The borrowed address is saved only on that invocation's stack.
  These output assertions are audited premises, not Z3 proofs of syscall
  implementations or assembly instructions.
- A RegionPool walked with no lock (`region_pool_first_unproven` and
  `region_pool_next_unproven`, GitHub issue #745) trusts that the pool's
  chunks are never shrunk while a walker may stand in one: the cursor reads
  the chunk list and slot bounds without the pool lock. Each slot it yields
  is validated again, under the lock, by `region_probe_held` (state and
  generation) before any record is read, so the walk can miss or repeat a
  slot during concurrent allocation but cannot reach a record that is not
  Held under the generation it names.
- A process record reference outlives the pool lock it was probed under
  (GitHub issue #745): `scheduled_process_record_locked`, `_current`,
  `_owned` and `_stopped` validate the Held slot under the pool lock, then
  transfer the loan to the run guard, the running process, the owner or the
  machine stop (`loan_transfer`) and let the pool lock go. That the record
  stays allocated while the reference lives rests on one fact the checker
  does not see: a process record is reaped (`scheduled_process_slot_remove`,
  which takes its Held permission back) only under the process-run guard,
  never while its process runs, and never while the machine is stopped.
  `RecordLifetime.tla` models that ordering (`ReadsOnlyLiveRecords`).
- `extern fn` and `extern symbol` declarations trust the linked symbol's ABI,
  effects, lifetime behavior, and implementation. Checker-only borrow and
  effect contracts cannot be verified against an unavailable body. Every call
  of an `extern fn` stands in `unsafe` (#2137), so what is trusted about a call
  is written in one of two places. A wrapper whose extern is safe for every
  argument, or whose types carry the condition, says why once. Any other caller
  says at the call why the condition holds, for example that a resumed frame's
  address space is current. No check compares these reasons with the assembly.
- An `unsafe fn` states its condition in a comment, and each call of one says in
  `unsafe` why it holds (#2137). The compiler checks that the mark is there,
  not that the reason is true. That a function of the kernel without the mark is
  safe for every argument is a judgment: for a raw pointer parameter the reasons
  stand in `scripts/raw_parameters.tsv`, for a bare address in no list. The
  table of built-ins marks those that count as
  one (WORDS.md); that the others are safe for every argument is trusted. So is
  the list of system calls in `kernel/arch/arm64/kernel/el0_plain.tkb` that name
  no memory of the caller, and that the one call in each other `el0_*.tkb` file
  there reaches no memory outside the slice that it is given.
- Boot, exception entry, context switching, user entry, and architectural
  probe assembly trust instruction semantics, register-save conventions,
  stack setup, privilege transitions, and linker placement. Generated layout
  fragments reduce duplicated constants but remain part of the compiler/build
  toolchain assumption.
- LLVM lowering, the assembler, linker scripts, firmware interfaces, and the
  target CPU are trusted to implement the representations and instructions the
  compiler requests.
  The private `publish_copy` result uses function-entry storage, with its
  reset still emitted at each copy; a real builtin-in-loop IR regression
  checks placement and confines its address to the internal stores/load.
  The staged overload verifies three disjoint operand roots. It relies on
  the caller's exclusive use of scratch, the lowerer's ordered sequence
  recheck and destination stores, and LLVM's field-copy and frame lowering.
  A scratch record is left unpublished when staging touches it. Bounded
  internal temporary lifetime does not prove total stack fit
  (see `docs/PUBLISH_COPY_STORAGE_REVIEW.md`).

- Kernel stack bytes (#637, #672) are accessed for poison fills and
  watermark scans in `kernel/kernel/stack_poison.tkb`. These operations
  borrow a live `StackBacking` bundle of seven independent page owners.
  Adoption fills the stack before storing its bundle in the process
  record. Watermark scans borrow the bundle from that record. The
  operations check the requested range against the backed extent,
  intersect it with each page in virtual stack order,
  and use that page's owner-derived physical base. The compiler's exact
  caller policy confines the anchor export to alias calculation and the
  seven-address export to mapping, poison operations, and the layout and
  fragmentation checks. The per-page address arithmetic and the identity
  mapping remain trusted. The linker-bounded boot, secondary, overflow,
  and IRQ poison ranges still rely on integer addresses from the linker
  until a section region source exists (#777).

Private files and narrow interfaces help contain these assumptions, but
containment is not proof of their implementation.

## Important facts not currently proved

Takibi does not currently establish all of the following:

- physical address provenance, backing, and lifetime at the declared
  `kernel/RAW_MINT_FILES` sites in the confined production builds. The
  confinement check restricts where type-checked raw access occurs. The
  compiler's virtual sources have their own trust boundary, and assembly
  and extern bodies remain outside this check. Builds that omit the policy
  have no mint-file restriction from this check;
- freedom from data races, deadlocks, priority inversion, or memory-ordering
  mistakes across CPUs, interrupts, and devices. One interrupt deadlock class
  is checked (#966): an unmasked lock declares `may_block`, so no
  `!{interrupt}` root reaches it, and ranks below every masking lock, so it
  never nests under one. What stays trusted is that each wrapper's band
  matches whether it masks (a lexical build check,
  `scripts/check_lock_rank_wrappers.py`), that every masking guard carries a
  `lock_guard_` annotation the rank check can see, and that the kernel is not
  preemptible (a `static_assert`);
- that an interrupt is silenced at its source. Checked since #774: each
  ordinary IRQ is a linear claim per source from `irq_take`
  (`kernel/platform/<target>/irq_source.tkb`), consumed only by that
  source's clear, whose `IrqAcked` is what `irq_eoi` takes, so a dispatch
  arm that skips a source's clear does not compile; GICC_EOIR is written
  only there and on the GIC's SGI paths (`scripts/check_irq_eoi.py`).
  Trusted: that each clear's handler really clears its source, and
  `irq_source_code`'s decode of the INTIDs;
- that `linux_user/intrusive_pool`'s generation counter never repeats an
  identity (#710): insert refuses with `Exhausted` once the last generation
  (the largest `usize`) is issued, before any mutation; the callers handle
  the case because the variant is closed, but the counter arithmetic itself
  is the library's code, checked at the boundary by a native fixture, not
  proved;
- that `FreelistCore`'s and the page allocator's generation counters never
  repeat an identity (#1241): the same rule, in `freelist_generation_after`
  and the checks in front of it; checked at the boundary by
  `linux_user/freelist_pool` and `page_generation_exhaustion_probe`, not
  proved;
- absence of stack overflow, resource exhaustion, or nontermination;
- correctness of linker scripts, memory maps, ABI declarations, assembly, LLVM,
  firmware, peripherals, or silicon;
- semantic correctness of protocols, device state machines, filesystems, or
  scheduler policy;
- confidentiality properties such as clearing every byte before exposing a
  page to another protection domain;
- absence of every architectural exception. The trap-site rejection covers only the
  compiler-recorded checks described above;
- that the RPi5 stick receives exactly `kernel/build/user/ext2.img` (#1218).
  The kernel embeds an LZ4 container and expands it at boot
  (`kernel/lib/lz4.tkb`, `kernel/lib/lz4_image.tkb`). Bounds are checked:
  every read and write of the codec is against its borrowed regions, and a
  malformed container ends in `Invalid`, under the trap-site rejection. The bytes
  are trusted to a host encoder and decoder (`scripts/lz4_image.py`, whose
  pack step decodes its own output and compares it with the image) and to
  `linux_user/lz4`, which checks the kernel decoder against the host
  encoder's bytes. The boot's read-back compare is against a second
  expansion, so it checks the USB path, not the codec.

What the hardware enforces rather than trusts (#1032, 2026-10-29): no page is
both writable and executable at EL1 or EL0. SCTLR_EL1.WXN is set on every
core (`kernel_mmu_activate`), the kernel identity maps only
`[kernel_text_start, kernel_text_end)` read-only executable and everything
else in its GiB UXN+PXN, and every user mapping carries PXN, so EL1 never
executes a user page. A kernel or user jump into written bytes faults; the
QEMU oops lane's `el1_exec_writable` and `el1_exec_user` modes are the
negative controls. What stays trusted is the descriptor construction itself
(`mmu_init_kernel_identity_tables`, `scripts/buildcheck_kernel_asm_invariants.py`
pins its UXN/PXN constants and the WXN bit in the linked image) and the
linker scripts' text-alignment assertions.

EL1 cannot touch user memory by accident (#1032, PAN slice). PSTATE.PAN is
set on every core at boot (`kernel_pan_require`, which halts a core
without FEAT_PAN) and on every exception entry (SCTLR_EL1.SPAN clear), so an
EL1 load or store to an EL0-accessible page faults. The only way to clear it
is the linear `UserAccessWindow` (`kernel/mm/user_access.tkb`), opened and
closed there around the one leaf that touches user memory, `user_copy`;
the compiler requires every opened window to be closed, and a range's base
has the refined type `{USER_TEXT_VA..<USER_RANGE_END as usize}`, so a
window dereferences only an address proven inside the user window. The
QEMU oops lane's `el1_read_user` mode is the negative control. Trusted: the
assembly leaves in `user_entry.S` (`scripts/buildcheck_kernel_asm_invariants.py`
refuses a PAN write anywhere else and an SCTLR write that leaves SPAN set),
and their callers (`scripts/allowed_callers.tsv`).

The range constructors use `user_range_span_ok` to check the requested
address span and its page permissions at runtime. Scalar and bulk-copy
accessors separately check their width or copy length against the admitted
range. These checks return ordinary fault results. They do not make the
pages stay: another thread may unmap one, and a write may find one still
copy-on-write. So a data abort of `user_copy` on an address of the user window
ends the copy early (`kernel_ddb_sync_dispatch`), and the accessor handles it
as an EL0 fault or reports a fault (#2372). Trusted: that the leaf counts only
bytes it has stored, and that no register it uses is live at
`user_copy_fault` but the count. An EL1 data abort anywhere else still stops
the kernel. For bulk copy-out, the source initialization requirement is
checked at compile time. The raw destination view and the PAN assembly remain
trusted boundaries.
Hardware PAN prevents a raw kernel dereference outside a window from
accessing EL0 pages. Kernel addresses are not one interval on RPi5
(#1184).

On AMD64 nothing in the tree opens SMAP's window: the compiler has no `stac`
or `clac` built-in (#2838). The generated AMD64 exception entry clears
RFLAGS.AC, and its `iretq` restores the interrupted value. No other AMD64 code
in the tree clears it.

The device mappings of `kernel/arch/amd64/mm/page_table.tkb` are uncached only
while entry 3 of IA32_PAT is UC, its value at reset. Nothing under
`kernel/arch/amd64` reads or writes that register; that the firmware leaves the
entry so is trusted.

Which GS base an AMD64 trap from ring 0 starts with is read at run time for
the seven vectors that can arrive next to a `swapgs` (SPEC.md,
`exception_entry`). Trusted, and typed by nothing: the kernel's GS base is in
the kernel half and no program's is (CR4.FSGSBASE clear, `arch_prctl`), those
vectors that can arrive while `rsp` is the program's have IST stacks, and the
handlers of the seven resume what the entry's one saved decision fits. The
entry of vectors 1, 8 and 18 refuses, with `#UD`, a second trap from ring 0 on
a stack whose mark a handler left, and the entry of the NMI runs a second one
after the first (SPEC.md, `exception_entry`). Trusted there, and typed by
nothing: the four stacks are distinct, the handlers of those vectors leave
only by returning, and no breakpoint stands on an instruction of the entries
or of their returns; a second NMI does not arrive before the first has copied
the CPU's words, nor a second trap of the other three before the mark is set
or after it is cleared. Trusted
too: a `dispatch` of vector 1, 8 or 18 taken from ring 3 returns the frame it
was given and keeps no address of it, since that frame is on the per-CPU IST
stack, which the next such trap reuses (#2898). That a
CPU does not speculate past the `lfence` which the entry puts after its
conditional `swapgs` (CVE-2019-1125) is the CPU vendor's statement; the tests
see the emitted instructions, not speculation.

Tests and hardware integration checks provide evidence for these properties;
they do not convert them into language theorems.

## Reproducible inventory

Run:

```sh
make trustedbasecheck
python3 scripts/measure_trusted_base.py --verbose
```

The normal output is a concise inventory. The verbose form lists the exact
depfile-derived source union, any kernel `.tkb` file outside
that union, and every unsafe block with its primary syntactic rationale.
Assembly is split into production handwritten, generated, and fixture input;
raw casts, MMIO, extern declarations, and DMA/cache operations are reported as
separate boundaries. Counts intentionally live in generated output rather than
this document so that prose cannot silently become a stale status dashboard.

Unsafe blocks, raw pointer casts and extern declarations are confined to
the trusted modules of `scripts/trusted_modules.tsv` (#1622): each row names
a kernel `.tkb` file, its count in each of the three categories and a reason.
`scripts/check_trusted_modules.py` (fast gate, lexical, counted as the
inventory counts) refuses one of the three in any unlisted file and holds
every row to its file in each category, so the inventory's counts only fall
and `--lower` records a fall in the same commit. The list covers every trust
class; it began as the files that held one of the three when the check was
added, and shrinking it is the follow-up work of #1618. Raw dereference
through an existing pointer is not one of the three; the raw-deref budget
below ratchets it.

Test machinery still runs at EL1 in the image every lane boots, so it stays
in the inventory as the kernel-test class. Each platform also has a
production root (#1630, maintainer decision D43): the same boot without the
self-test driver, the boot probes and the ext2 fixture. Every land builds
it and refuses any kernel-test file in its depfile (the production-image
check of `docs/BUILD_CHECKS.md`; #1629 inverted the counter hooks, and
#1641 split `workload_evidence.tkb` into the production per-core profile
counters, `workload_profile.tkb`, and the kernel-test workload probes the
production paths reach through root-supplied hooks). What
that establishes is what the production image compiles; whether it boots is
not checked per land.

The trust ledger keeps the dated series those counts form
(`docs/TRUST_LEDGER.json`, #986 slice 1). Each entry records the date, the
HEAD it measured and one count per category -- the frame (`RAW_MINT_FILES`
files and lines, `DEVICE_SEMANTICS_FILES`), the raw dereference budget,
production `unsafe` blocks, assembly lines, `extern fn`, ordinary per-CPU
arrays and per_cpu stores, raw `cpu_id()` calls, `kernel_invariant_stop`
sites, the frame API ratchet, the scripts this document names as carrying trust
(`scripts/trust_checks.tsv`, each with its successor), the TLA+ review stamps,
the `static_assert` premises on `KERNEL_PREEMPTIBLE` and the core count, generated
raw sites apart from kernel files, each second judge's disagreements that became
defects (`scripts/trust_judge_defects.tsv`), and, with a build, `--facts
rawsites.tsv` per target and per mint file, the same total without the
probe-linked `*_evidence.tkb` files (computed from the facts; no such image is
built), and each judge's obligations -- and, for every count that moved,
why: a fallen trust count names the rule that retired it (a name from
`RULES` in `scripts/check_trust_ledger.py`), a risen one the issue that
accepted it. `make langcheck` refuses an unattributed change, a tree whose
trust counts exceed the last entry, and a script named here with no row in
`scripts/trust_checks.tsv`. Publication also requires a ledger entry for
every fall in a recorded source trust count. Append the entry with its
reviewed retiring rule before landing. Build-only counts still use the
optional matching build inputs when appending an entry.
`make trustedbasecheck` prints every category with
its count and date, and the total of discrete premises a trust-relevant change
is reviewed against (DECISIONS 2026-10-13). Append an entry with

```sh
python3 scripts/check_trust_ledger.py --append --build-dir kernel/build \
    --reason raw_mint_files='IoHandle: ...' --reason unsafe_blocks='#NNN ...'
```

The ledger reports `kernel_invariant_stop` sites as their own row: they
contain a failed premise, they do not remove trust (DECISIONS 2026-10-25).

Unsafe blocks are reported as both a count and the number of lines they
enclose, because those two move independently and only the second is the size
of what the compiler cannot check. Splitting one routine into named
single-access primitives raises the block count while lowering the enclosed
lines; wrapping a longer body in one block does the reverse. Read the pair.

Both production kernels enforce `--confine-raw-authority`. A raw-pointer
dereference outside a file listed in `kernel/RAW_MINT_FILES` is a compile
error even inside an `unsafe` block. The provenance and lifetime claims
made by a declared mint remain trusted. The separate dereference audit
counts raw accesses independently of `unsafe` blocks. The compiler lists
every such site with
`--facts DIR`, in `DIR/rawderef.tsv` (`p.field`, `*p`, `p[i]`, and a store through
each; `*io T` and `*align(N) T` are marked; references, slices and arrays are
not raw pointers and are not listed). Each kernel object and standalone
EL0 Takibi payload object's build holds the list to the per-file budget in
`scripts/raw_deref_budget.tsv` with
`python3 scripts/measure_trusted_base.py --check-raw-deref`: a file with no
row, over its row or under its row fails, so the number moves down only by an
edit made on purpose (`--lower` makes it). A zero-site source has no row:
its first raw dereference is refused until declared. A successful audit must
still name a nonempty compiled source set in its depfile. The shared EL0
compile recipe and `check_el0_raw_deref_audit.py` keep every Takibi object
linked into a PIE on this gate. The budget names a reason for each file and
counts access sites. The mint list separately defines where the production
compiler permits raw access.

A saved exception frame is a `FrameRef` (`kernel/arch/arm64/kernel/frame_ref.tkb`),
one private `usize`, so one register at the assembly boundary. Its words are
read and written only through accessors named for what they hold, each bounded
by a refined index, and the generic word access is private to that file.
`frame_ref_from_entry` trusts the address handed over by an exception entry.
`frame_ref_from_el0_entry` trusts the lower-EL entry or its probe stand-in.
`frame_ref_from_saved` trusts the owning process record's `saved_sp`.
`frame_ref_fresh` trusts the construction path to write the frame whole before
resume. Each of the four is an `unsafe fn`: its caller states why the address is one.
`frame_interrupted_stack_word` (GitHub issue #497, the sampling profiler's
frame-pointer walk) reads a word above an EL1 frame, on the kernel stack the
frame interrupted, only inside [frame + EXC_CONTEXT_SIZE, top of the frame's
2^(KERNEL_STACK_SHIFT+1) run); it trusts that the frame sits on such a run's
upper half, which the generated entry's stack guard checks, and that the
whole run is mapped RAM. The profile dump (`profile_session_dump`) walks every
core's buffer from DDB with the other cores stopped; it takes each buffer's
lock, so the trust is the world stop's, as for every DDB reporter.
The compiler rejects default construction of a private ownership-bearing
representation outside its declaring file. For `FrameRef`, this includes
direct declarations and by-value construction through tuples, variants and
generic substitution, including within `unsafe` (SPEC.md, "Weakening";
`private-default-construction` compiler tests). Same-file defaults remain
legal to the compiler. The lexical `check_stack_proof_states.py` gate also
rejects direct default `FrameRef` declarations in the maintained kernel.
The mint's address-to-frame correspondence remains trusted.
A frame is affine and carries the process and exception-level indices as
`FrameRef[process, level]`. Each mint takes a generation, which supplies
the process index. The saved-frame mint has one caller,
`scheduled_process_saved_frame`, which takes the process's
`ScheduledProcessOwner`, so a delivery into a parked process (wait4's status
and pid, a signal wake, a UART byte, a deadline result) writes a frame whose
index is that owner's, and a frame of another process is a static mismatch.
`el0_context_resume` consumes its frame, so a frame used after it is refused.
The level names where the frame returns (`ExceptionLevel::El0` or `El1`,
GitHub issue #992; the spelling is provisional until #1006). Its value
comes from the mode field of the SPSR word in the frame.
`frame_ref_from_entry`, `frame_ref_from_saved` and `frame_level` read that word
and return a `LeveledFrame`, so a process
preempted inside the kernel comes back from its record as an El1 frame.
Every writer of a frame word takes the El0 form, and the SPSR writer keeps
M at EL0t, so no write moves a frame between levels and a delivery into an
El1 frame is a static mismatch; deliveries reach a parked frame through
`scheduled_process_parked_frame`, which fail-stops on an El1 one. What the
index trusts: that the SPSR word is what `el0_context_resume` restores
(its generated restore), that `frame_ref_from_el0_entry`'s callers are the
syscall entry's lower-EL vector or a probe's stand-in, and that
`frame_ref_fresh`'s two callers write the frame whole before it is resumed;
`scripts/allowed_callers.tsv` holds the callers of all five mints.
One writer sets an EL1 mode, `frame_handmade_kernel` (named `frame_handmade_el1` before #1551), for the boot probe that
erets through such a frame and returns to its caller (GitHub issue #1194);
the same table holds its one caller, and it takes an address, so it makes
no frame of either level.
What the index does not say is where it comes from at an entry: the entry
mint is given the CPU's current generation, so that a frame entering on this
CPU is indexed by whichever process this CPU runs, and the scheduler, which
writes `saved_sp` from the entered frame, still relies on that being the same
process as `current_handle`. The clone continuation runs on the parent's
stack while logical current names the constructing child. Its run-locked
snapshot checks the child's parent handle against the physical stack handle
by slot and generation, the parent's running state and stack owner, and
the whole source-frame extent. It uses the child's existing saved stack
top. The frame copy runs after unlocking, with separate parent and child
indices and the clone preemption span still live. It relies on the assembly
entry for the scalar address and alignment, on the child's established
stack layout for the destination extent, and on the existing scheduler
stack exclusion after unlocking. `scripts/allowed_callers.tsv` holds the
callers of each mint and `scripts/check_stack_proof_states.py` lists the few
seams where a frame address is still a bare `usize` (an
assembly ABI, a stack-bound comparison, the debugger). What a block's result
was is a closed variant (`BlockSwitch`, `TimerSwitch`, `ExitSwitch`,
`CloneInstall`), not an integer with sentinel values; only the assembly's own
encoding of an exit, `SyscallAction::CloneParent`, still has one, and
`kernel_syscall_clone_parent_action` is the single place that writes it.

The classifier is deliberately mechanical. A block containing several kinds
of operation receives one primary category, so the detailed list is a review
queue rather than a semantic proof. A new explicit escape surface must either
fit a documented category or make the inventory report it as unclassified.
When one block contains a raw atomic intrinsic and another recognized pattern,
the atomic rationale is its primary category. Which files may call a raw
atomic intrinsic is the compiler's mint list (GitHub issue #989), not the
inventory's.
Language guarantee changes belong in `SPEC.md` and must also be reflected here
when they change the meaning of a trusted boundary.

### Virtio queue lock and address boundary

The queues' memory and addresses are the compiler's since GitHub issue #2550
(`kernel/drivers/virtio_queue.tkb`, above). `scripts/check_virtio_net_queue_lock.py`
holds what is left of the former source policy: the net driver's receive and
refill try the block-device lock before they change anything, and a transmit
gives it back before it waits. It is bounded repository enforcement.
Trusted: fixed physical mapping, hardware retaining the programmed addresses,
and that the registers of a queue get the addresses of that queue's owners.
A CPU lock does not prove device quiescence.

The net used-ring address metadata is `[AtomicWord; 2]`: queue setup publishes
it with a release store and the stopped DDB adapter loads it acquire. The
existing closed setup premise fixes the queue index, programmed value and
position after queue_ready. The readiness/zero checks and subsequent raw
acquire ring read are unchanged. Atomic address access does not prove ring
ownership, DMA quiescence or hardware coherence; those remain the existing
stop/device boundary. The native provider also loads the typed cells.

The isolated DMA fixture also simulates the net device's RX used-entry
publication: three explicit volatile stores of id, length and used index.
These test inputs exercise the actual driver with the actual shared lock
held, then verify preserved pending ownership and drain after release.
The fixture runs only through the isolated DMA overlay entry, with IRQs
masked and no peer CPU; it is absent from both production entry graphs.
Its per-file IO budget records those exact stores, without changing a
production raw budget or treating the file as exempt. This is CPU state
contract evidence, not physical IRQ delivery or cache-coherence evidence.

## Root activation entry association

Activation borrows a Running current witness or a retained owner and its
same-generation Running reservation; the permanent boot entry selects only
root zero. The private erased RootHeld view stays inside the entry module.
A prepared token alone does not retain a borrow: commit requires the actual
current or retained-owner authority again and checks the saved backing identity.
The install takes the ASID (#1738). Image mapping retains its explicit target independently.

`scripts/check_root_held_entries.py` closes the three constructor and eight
small adapter source shapes, explicit image-target propagation and private
Running reservation factory. The compiler caller policy confines those mints
and the hardware
installation leaves, including the checked Running-state factory callers.
These are bounded source/callgraph policies; physical owner/root association,
typestate transition implementations and the permanent boot root remain trusted.
They do not prove arbitrary control flow, general returned-view lifetime, or
page-table write authority.

The private init report display word stores only the pure shell-code projection
of the typed reaped callback. AtomicWord excludes plain cell access, not an
incorrect projection or publication order. The existing pending/reported flags
carry readiness; zero is a valid code. ProcessEnd, wait4 and SIGCHLD remain
closed variants. Source review and the exhaustive native wait_status test cover
the projection; the existing callback/publication protocol remains trusted.

The three retained TCP cost records use existing AtomicWord fields. Typed
access excludes plain field loads/stores; CPU-0-only writer/reader ordering
and valid sample phases remain trusted. The four stores follow all four
lock/owner timings, and the four loads follow each timed sharing pair. No
atomic multiword snapshot or whole mailbox protocol proof is implied.

The pending TCP chain probe owns its zero frame locally. Existing checked
constant-bound initialization and the borrowed nonretaining copy API replace
the mutable global allowance. The retransmit implementation still copies
1514 bytes to its owned entry only when no kept slot is supplied. Its existing
raw entry access, compiler/lowering correctness and nested call-stack capacity
remain trusted; the measured per-function ceiling is not a whole-path bound.
See docs/TCP_PROBE_LOCAL_FRAME_SPACE.md for the storage lifetime measurement.

The retransmit chain/retry guard also carries the existing counted
PreemptOff span. Type checks exclude blocking while the guard is live and
retain rank, mutex identity and handler restrictions. The mint's count
effect and the physical lock primitives remain reviewed implementation
boundaries. Source tests check the wrapper's begin/acquire and release/end
ordering. Per-entry retry association remains module-private.
See docs/TCP_RETX_GUARD_SPACE.md for the linked-image and static-frame cost.

The compiled kernel caller policy uses `scripts/allowed_callers.tsv`.
Independent CPU-authority and global-admission audits still use
`scripts/kernel_caller_facts.py` to read their selected rows and
compare them with the emitted graph.
